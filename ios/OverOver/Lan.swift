import Darwin
import Foundation

/// The Wi-Fi side: phone to phone on the same Wi-Fi or on one phone's hotspot. Nothing goes to the internet.
/// Keep in step with android/src/ph/overover/Lan.java.
final class Lan {
    typealias Streams = (input: InputStream, output: OutputStream)

    private var source: DispatchSourceRead?
    private(set) var port: UInt16 = 0

    /// This phone's IPv4 addresses on Wi-Fi (en0) or its own hotspot (bridge).
    static func addresses() -> [[UInt8]] {
        var found: [[UInt8]] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var next = head
        while let item = next {
            next = item.pointee.ifa_next
            let flags = Int32(item.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, let address = item.pointee.ifa_addr,
                  address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let name = String(cString: item.pointee.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") || name.hasPrefix("ap") else { continue }
            let raw = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let b = withUnsafeBytes(of: raw) { [UInt8]($0) }
            let local = b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168)
            if local { found.append(b) }
        }
        return found
    }

    /// Waits for the other phone. Results come on the main thread.
    func listen(_ taker: @escaping (Streams) -> Void) {
        close()
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var address = Lan.address([0, 0, 0, 0], port: 0)
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, size) }
        }
        guard bound == 0, Darwin.listen(fd, 4) == 0 else {
            _ = Darwin.close(fd)
            return
        }
        var length = size
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        port = UInt16(bigEndian: address.sin_port)
        let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        s.setEventHandler {
            let phone = Darwin.accept(fd, nil, nil)
            if phone >= 0, let streams = Lan.streams(phone) { taker(streams) }
        }
        s.setCancelHandler { _ = Darwin.close(fd) }
        s.resume()
        source = s
    }

    func close() {
        source?.cancel()
        source = nil
        port = 0
    }

    /// Tries the addresses in turn, the same network as ours first. Answers once, on the main thread; nil means none worked.
    static func dial(_ there: [[UInt8]], port: UInt16, done: @escaping (Streams?) -> Void) {
        let mine = addresses()
        let near = there.filter { a in mine.contains { $0.prefix(3) == a.prefix(3) } }
        let far = there.filter { a in !mine.contains { $0.prefix(3) == a.prefix(3) } }
        DispatchQueue.global(qos: .userInitiated).async {
            for a in near + far {
                if let fd = connect(a, port: port) {
                    DispatchQueue.main.async { done(streams(fd)) }
                    return
                }
            }
            DispatchQueue.main.async { done(nil) }
        }
    }

    private static func connect(_ to: [UInt8], port: UInt16) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        var target = address(to, port: port)
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, size) }
        }
        if result == 0 { return fd }
        if errno == EINPROGRESS {
            var wait = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            var problem: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            if poll(&wait, 1, 2000) == 1, getsockopt(fd, SOL_SOCKET, SO_ERROR, &problem, &length) == 0, problem == 0 { return fd }
        }
        _ = Darwin.close(fd)
        return nil
    }

    private static func address(_ b: [UInt8], port: UInt16) -> sockaddr_in {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        let host = UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
        a.sin_addr = in_addr(s_addr: host.bigEndian)
        return a
    }

    private static func streams(_ fd: Int32) -> Streams? {
        var on: Int32 = 1
        let size = socklen_t(MemoryLayout<Int32>.size)
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, size)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, size)
        var read: Unmanaged<CFReadStream>?
        var write: Unmanaged<CFWriteStream>?
        CFStreamCreatePairWithSocket(kCFAllocatorDefault, fd, &read, &write)
        guard let r = read?.takeRetainedValue(), let w = write?.takeRetainedValue() else {
            _ = Darwin.close(fd)
            return nil
        }
        let key = CFStreamPropertyKey(rawValue: kCFStreamPropertyShouldCloseNativeSocket)
        CFReadStreamSetProperty(r, key, kCFBooleanTrue)
        CFWriteStreamSetProperty(w, key, kCFBooleanTrue)
        return (r as InputStream, w as OutputStream)
    }
}
