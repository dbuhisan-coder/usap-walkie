import Foundation

protocol TalkListener: AnyObject {
    func talkPeer(_ on: Bool)
    func talkAudio(_ pcm: [Int16])
    /// Our turn ended without the user letting go.
    func talkCut()
}

/// Whose turn it is, and the voice itself. Every message is numbered and goes out on all links at once; the
/// receiver uses the first copy and ignores the rest. So when Bluetooth or Wi-Fi drops, the other carries on
/// without a gap. Keep in step with android/src/ph/overover/core/Talk.java, which is covered by tests.
final class Talk {
    private let host: Bool
    private weak var listener: TalkListener?
    private var wires: [Wire] = []
    private var encoder = Adpcm()
    private var talking = false, peerTalking = false
    private var talkSince = Date(), lastAudio = Date()
    private var sent: UInt32 = 0
    private var seen: UInt32 = 0

    init(host: Bool, listener: TalkListener) {
        self.host = host
        self.listener = listener
    }

    func add(_ w: Wire) { wires.append(w) }

    func remove(_ w: Wire) {
        wires.removeAll { $0 === w }
        guard wires.isEmpty else { return }
        talking = false
        if peerTalking {
            peerTalking = false
            listener?.talkPeer(false)
        }
    }

    /// The other phone began a new life of its app, so its numbering starts over.
    func peerRestarted() { seen = 0 }

    /// False when the other person is already talking.
    func start() -> Bool {
        guard !wires.isEmpty, !talking, !peerTalking else { return false }
        talking = true
        talkSince = Date()
        encoder = Adpcm()
        send(.start, [])
        return true
    }

    func audio(_ pcm: [Int16]) {
        if talking { send(.audio, encoder.encode(pcm)) }
    }

    func stop() {
        guard talking else { return }
        talking = false
        send(.stop, [])
    }

    private func send(_ kind: Wire.Message, _ payload: [UInt8]) {
        sent &+= 1
        let n = sent
        let number: [UInt8] = [UInt8(n & 255), UInt8(n >> 8 & 255), UInt8(n >> 16 & 255), UInt8(n >> 24)]
        for w in wires { w.send(kind, number + payload) }
    }

    func receive(_ kind: Wire.Message, _ m: [UInt8]) {
        guard m.count >= 4 else { return }
        let n = UInt32(m[0]) | UInt32(m[1]) << 8 | UInt32(m[2]) << 16 | UInt32(m[3]) << 24
        guard Int32(bitPattern: n &- seen) > 0 else { return }      // the other link was faster
        seen = n
        if kind == .stop {
            guard peerTalking else { return }
            peerTalking = false
            listener?.talkPeer(false)
            return
        }
        // Voice also opens a turn, in case the start was lost together with a link.
        if !peerTalking {
            if talking {
                if host { return }
                stop()
                listener?.talkCut()
            }
            peerTalking = true
            listener?.talkPeer(true)
        }
        lastAudio = Date()
        if kind == .audio, let pcm = Adpcm.decode(Array(m.dropFirst(4))) { listener?.talkAudio(pcm) }
    }

    func tick() {
        if peerTalking, Date().timeIntervalSince(lastAudio) > 1.5 {
            peerTalking = false
            listener?.talkPeer(false)
        }
        if talking, Date().timeIntervalSince(talkSince) > 60 {
            stop()
            listener?.talkCut()
        }
    }
}
