import Foundation

protocol SessionListener: AnyObject {
    /// The other phone said hello. Call refuse() if it does not belong here.
    func sessionHello(channelId: [UInt8], phoneId: [UInt8], peerName: String)
    /// This channel already has two people.
    func sessionRefused()
    func sessionPeerTalk(_ on: Bool)
    func sessionAudio(_ pcm: [Int16])
    /// Our turn ended without the user letting go.
    func sessionTalkCut()
    /// peerLeft is true when the other person tapped Leave; false when the link dropped.
    func sessionClosed(peerLeft: Bool)
    func sessionWrongVersion()
}

/// One conversation between two phones. Runs entirely on the main run loop.
/// Keep in step with android/src/ph/overover/core/Session.java, which documents the messages.
final class Session: NSObject, StreamDelegate {
    private enum Kind: UInt8 { case hello = 1, start, audio, stop, ping, bye, full }
    private static let version: UInt8 = 2
    private static let mark: UInt8 = 0xA5
    private static let maxQueuedAudio = 25   // 1 second

    private let input: InputStream
    private let output: OutputStream
    private let link: AnyObject     // keeps the Bluetooth channel alive
    private let host: Bool
    private let channelId: [UInt8], phoneId: [UInt8]    // 8 bytes each
    private let name: String
    private weak var listener: SessionListener?

    private var inbox: [UInt8] = []
    private var queue: [(kind: Kind, bytes: [UInt8])] = []
    private var sent = 0            // bytes of queue[0] already written
    private var encoder = Adpcm()
    private var ready = false, talking = false, peerTalking = false, closed = false
    private var talkSince = Date(), lastAudio = Date(), lastReceived = Date(), lastSent = Date()
    private var watch: Timer?

    init(input: InputStream, output: OutputStream, link: AnyObject, host: Bool,
         channelId: [UInt8], phoneId: [UInt8], name: String, listener: SessionListener) {
        self.input = input
        self.output = output
        self.link = link
        self.host = host
        self.channelId = channelId
        self.phoneId = phoneId
        self.name = name
        self.listener = listener
    }

    func start() {
        lastReceived = Date()
        for s in [input, output] as [Stream] {
            s.delegate = self
            s.schedule(in: .main, forMode: .common)
            s.open()
        }
        send(.hello, [Session.version] + channelId + phoneId + Array(name.utf8))
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        watch = t
    }

    /// False when the other person is already talking.
    func startTalk() -> Bool {
        guard !closed, ready, !talking, !peerTalking else { return false }
        talking = true
        talkSince = Date()
        encoder = Adpcm()
        send(.start)
        return true
    }

    func sendAudio(_ pcm: [Int16]) {
        guard talking, !closed else { return }
        if queue.filter({ $0.kind == .audio }).count >= Session.maxQueuedAudio {
            // Never drop a message that is already partly written.
            let from = sent > 0 ? 1 : 0
            if let i = queue.indices.dropFirst(from).first(where: { queue[$0].kind == .audio }) { queue.remove(at: i) }
        }
        send(.audio, encoder.encode(pcm))
    }

    func stopTalk() {
        guard talking else { return }
        talking = false
        send(.stop)
    }

    /// User tapped Leave: tell the other phone, then hang up. No sessionClosed follows.
    func leave() { say(.bye) }

    /// Turns away a phone that does not belong to this channel. No sessionClosed follows.
    func refuse() { say(.full) }

    private func say(_ last: Kind) {
        guard !closed else { return }
        closed = true
        watch?.invalidate()
        queue = sent > 0 ? Array(queue.prefix(1)) : []
        send(last)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.closeStreams() }
    }

    private func send(_ kind: Kind, _ payload: [UInt8] = []) {
        let n = payload.count
        queue.append((kind, [Session.mark, kind.rawValue, UInt8(n & 255), UInt8(n >> 8)] + payload))
        flush()
    }

    private func flush() {
        while let first = queue.first, output.hasSpaceAvailable {
            let left = first.bytes.count - sent
            let n = first.bytes.withUnsafeBufferPointer { output.write($0.baseAddress! + sent, maxLength: left) }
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
            guard !closed else { return }
            var buffer = [UInt8](repeating: 0, count: 2048)
            while !closed, input.hasBytesAvailable {
                let n = input.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                lastReceived = Date()
                inbox.append(contentsOf: buffer[0..<n])
                parse()
            }
        case .errorOccurred, .endEncountered:
            finish(peerLeft: false)
        default:
            break
        }
    }

    private func parse() {
        var at = 0
        while !closed, inbox.count - at >= 4 {
            let length = Int(inbox[at + 2]) | Int(inbox[at + 3]) << 8
            guard inbox[at] == Session.mark, length <= 1024 else {
                finish(peerLeft: false)
                return
            }
            guard inbox.count - at >= 4 + length else { break }
            let payload = Array(inbox[(at + 4)..<(at + 4 + length)])
            if let kind = Kind(rawValue: inbox[at + 1]) { receive(kind, payload) }
            at += 4 + length
        }
        inbox.removeFirst(at)
    }

    private func receive(_ kind: Kind, _ p: [UInt8]) {
        switch kind {
        case .hello where !ready:
            guard p.count >= 17, p[0] == Session.version else {
                listener?.sessionWrongVersion()
                return
            }
            ready = true
            listener?.sessionHello(channelId: Array(p[1..<9]), phoneId: Array(p[9..<17]),
                                   peerName: String(decoding: p[17...], as: UTF8.self))
        case .start:
            if talking {
                if host { return }
                stopTalk()
                listener?.sessionTalkCut()
            }
            peerTalking = true
            lastAudio = Date()
            listener?.sessionPeerTalk(true)
        case .audio where peerTalking:
            lastAudio = Date()
            if let pcm = Adpcm.decode(p) { listener?.sessionAudio(pcm) }
        case .stop where peerTalking:
            peerTalking = false
            listener?.sessionPeerTalk(false)
        case .full:
            listener?.sessionRefused()
        case .bye:
            finish(peerLeft: true)
        default:
            break
        }
    }

    private func tick() {
        guard !closed else { return }
        let now = Date()
        if now.timeIntervalSince(lastReceived) > 10 {
            finish(peerLeft: false)
            return
        }
        if peerTalking, now.timeIntervalSince(lastAudio) > 1.5 {
            peerTalking = false
            listener?.sessionPeerTalk(false)
        }
        if talking, now.timeIntervalSince(talkSince) > 60 {
            stopTalk()
            listener?.sessionTalkCut()
        }
        if queue.isEmpty, now.timeIntervalSince(lastSent) > 2 { send(.ping) }
        flush()
    }

    private func finish(peerLeft: Bool) {
        guard !closed else { return }
        closed = true
        watch?.invalidate()
        closeStreams()
        listener?.sessionClosed(peerLeft: peerLeft)
    }

    private func closeStreams() {
        for s in [input, output] as [Stream] {
            s.delegate = nil
            s.close()
            s.remove(from: .main, forMode: .common)
        }
    }
}
