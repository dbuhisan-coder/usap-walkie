import Foundation

protocol WireListener: AnyObject {
    func wire(_ w: Wire, got kind: Wire.Message, _ payload: [UInt8])
    /// Once, unless we closed it ourselves.
    func wireDown(_ w: Wire)
}

/// One link to the other phone, over Bluetooth or Wi-Fi. It only carries messages and notices when the link dies.
/// Runs on the main run loop. Keep in step with android/src/ph/overover/core/Wire.java, which documents the messages.
final class Wire: NSObject, StreamDelegate {
    enum Way { case bluetooth, wifi }
    enum Message: UInt8 { case hello = 1, start, audio, stop, ping, bye, full, place }

    private static let mark: UInt8 = 0xA5
    private static let maxQueuedAudio = 25   // 1 second

    let way: Way
    private let input: InputStream
    private let output: OutputStream
    private let link: AnyObject?    // keeps the Bluetooth channel alive
    private weak var listener: WireListener?
    private let deadAfter: TimeInterval

    private var inbox: [UInt8] = []
    private var queue: [(kind: Message, bytes: [UInt8])] = []
    private var sent = 0            // bytes of queue[0] already written
    private var greeted = false, closed = false
    private var began = Date(), lastReceived = Date(), lastSent = Date()
    private var watch: Timer?

    init(way: Way, input: InputStream, output: OutputStream, link: AnyObject?, listener: WireListener) {
        self.way = way
        self.input = input
        self.output = output
        self.link = link
        self.listener = listener
        // Bluetooth reports a lost link by itself but can stall for a while; a Wi-Fi connection just goes silent.
        deadAfter = way == .wifi ? 5 : 10
    }

    func start(hello: [UInt8]) {
        began = Date()
        lastReceived = began
        for s in [input, output] as [Stream] {
            s.delegate = self
            s.schedule(in: .main, forMode: .common)
            s.open()
        }
        send(.hello, hello)
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        watch = t
    }

    func send(_ kind: Message, _ payload: [UInt8] = []) {
        guard !closed else { return }
        if kind == .audio, queue.filter({ $0.kind == .audio }).count >= Wire.maxQueuedAudio {
            // Never drop a message that is already partly written.
            let from = sent > 0 ? 1 : 0
            if let i = queue.indices.dropFirst(from).first(where: { queue[$0].kind == .audio }) { queue.remove(at: i) }
        }
        push(kind, payload)
    }

    /// Hangs up, with a parting message if given. No wireDown follows.
    func close(_ last: Message? = nil) {
        guard !closed else { return }
        closed = true
        watch?.invalidate()
        guard let last = last else {
            closeStreams()
            return
        }
        queue = sent > 0 ? Array(queue.prefix(1)) : []
        push(last, [])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.closeStreams() }
    }

    private func push(_ kind: Message, _ payload: [UInt8]) {
        let n = payload.count
        queue.append((kind, [Wire.mark, kind.rawValue, UInt8(n & 255), UInt8(n >> 8)] + payload))
        flush()
    }

    private func flush() {
        while let first = queue.first, output.hasSpaceAvailable {
            let done = sent
            let left = first.bytes.count - done
            let n = first.bytes.withUnsafeBufferPointer { output.write($0.baseAddress! + done, maxLength: left) }
            if n <= 0 { return }
            lastSent = Date()
            sent += n
            if sent == first.bytes.count {
                queue.removeFirst()
                sent = 0
            }
        }
    }

    func stream(_ stream: Stream, handle event: Stream.Event) {
        switch event {
        case .hasSpaceAvailable:
            flush()
        case .hasBytesAvailable:
            var buffer = [UInt8](repeating: 0, count: 2048)
            while !closed, input.hasBytesAvailable {
                let n = input.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                lastReceived = Date()
                inbox.append(contentsOf: buffer[0..<n])
                parse()
            }
        case .errorOccurred, .endEncountered:
            down()
        default:
            break
        }
    }

    private func parse() {
        var at = 0
        while !closed, inbox.count - at >= 4 {
            let length = Int(inbox[at + 2]) | Int(inbox[at + 3]) << 8
            guard inbox[at] == Wire.mark, length <= 1024 else {
                down()
                return
            }
            guard inbox.count - at >= 4 + length else { break }
            let payload = Array(inbox[(at + 4)..<(at + 4 + length)])
            let kind = Message(rawValue: inbox[at + 1])
            at += 4 + length
            guard let k = kind else { continue }
            if k == .hello { greeted = true }
            if k != .ping, greeted || k == .full { listener?.wire(self, got: k, payload) }
        }
        inbox.removeFirst(at)
    }

    private func tick() {
        guard !closed else { return }
        let now = Date()
        if now.timeIntervalSince(lastReceived) > deadAfter || (!greeted && now.timeIntervalSince(began) > 8) {
            down()
            return
        }
        if queue.isEmpty, now.timeIntervalSince(lastSent) > 1 { push(.ping, []) }
        flush()
    }

    private func down() {
        guard !closed else { return }
        closed = true
        watch?.invalidate()
        closeStreams()
        listener?.wireDown(self)
    }

    private func closeStreams() {
        for s in [input, output] as [Stream] {
            s.delegate = nil
            s.close()
            s.remove(from: .main, forMode: .common)
        }
    }
}
