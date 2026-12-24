import AVFoundation
import Combine
import CoreBluetooth
import UIKit

/// The state behind every screen. Main thread only.
final class Radio: ObservableObject, SessionListener {
    enum Screen { case home, starting, joining, connecting, talk }

    @Published var screen = Screen.home
    @Published var notice: String?
    @Published var offerSettings = false
    @Published var title = ""
    @Published var hint = ""
    @Published var phones: [Joiner.Found] = []
    @Published var peer = ""
    @Published var talking = false
    @Published var listening = false
    @Published var micBusy = false
    @Published var level: CGFloat = 0
    @Published var name: String { didSet { UserDefaults.standard.set(name, forKey: "name") } }

    private let host = Host()
    private var joiner: Joiner?
    private var session: Session?
    private var speaker: Speaker?
    private let mic = Mic()
    private var asHost = false
    private var rejoin: String?
    private var lettingGo = false

    init() {
        name = UserDefaults.standard.string(forKey: "name") ?? UIDevice.current.name
        host.onOpened = { [weak self] in self?.open($0, asHost: true) }
        host.onFailed = { [weak self] in self?.goHome($0) }
    }

    var myName: String {
        let n = Ble.fitName(name)
        return n.isEmpty ? "iPhone" : n
    }

    // MARK: Starting and joining

    func begin(asHost: Bool) {
        AVAudioSession.sharedInstance().requestRecordPermission { ok in
            DispatchQueue.main.async {
                guard ok else {
                    self.goHome("Over Over needs the microphone to work. Allow it in Settings.", settings: true)
                    return
                }
                self.rejoin = nil
                if asHost { self.startHost() } else { self.startJoin() }
            }
        }
    }

    private func startHost(why: String? = nil) {
        hangUp()
        asHost = true
        wait(.starting, why ?? "Waiting For The Other Phone",
             "On the other phone, open Over Over and tap Join A Channel. It will see “\(myName)”.")
        host.start(name: myName)
    }

    private func startJoin() {
        hangUp()
        asHost = false
        if let who = rejoin {
            wait(.joining, "Connection Lost", "Move closer to \(who). Reconnecting by itself.")
        } else {
            wait(.joining, "Looking For A Channel", "On the other phone, open Over Over and tap Start A Channel.")
        }
        let j = Joiner()
        joiner = j
        j.onList = { [weak self] in self?.found($0) }
        j.onOpened = { [weak self] in self?.open($0, asHost: false) }
        j.onFailed = { [weak self] message in
            guard let self = self else { return }
            if self.rejoin != nil { self.startJoinSoon() } else { self.goHome(message) }
        }
        j.start()
    }

    private func startJoinSoon() {
        let who = rejoin
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            if self.screen != .home, self.rejoin != nil, self.rejoin == who { self.startJoin() }
        }
    }

    private func found(_ list: [Joiner.Found]) {
        guard screen == .joining else { return }
        if let who = rejoin {
            // iPhones shorten the name they advertise, so a matching start is enough.
            if let f = list.first(where: { who.hasPrefix($0.name) || $0.name.hasPrefix(who) }) { joiner?.connect(f) }
        } else {
            phones = list
        }
    }

    func join(_ f: Joiner.Found) {
        wait(.connecting, "Connecting", "Joining \(f.name).")
        joiner?.connect(f)
    }

    private func wait(_ s: Screen, _ title: String, _ hint: String) {
        phones = []
        self.title = title
        self.hint = hint
        show(s)
    }

    private func show(_ s: Screen) {
        screen = s
        UIApplication.shared.isIdleTimerDisabled = s != .home
    }

    // MARK: The conversation

    private func open(_ channel: CBL2CAPChannel, asHost: Bool) {
        guard let input = channel.inputStream, let output = channel.outputStream else {
            goHome("Could not connect. Try again.")
            return
        }
        Sound.activate()
        speaker = Speaker()
        let s = Session(input: input, output: output, link: channel, host: asHost, name: myName, listener: self)
        session = s
        s.start()
    }

    func sessionReady(peerName: String) {
        peer = peerName.trimmingCharacters(in: .whitespaces).isEmpty ? "The Other Phone" : peerName
        rejoin = nil
        notice = nil
        show(.talk)
    }

    func sessionPeerTalk(_ on: Bool) {
        if !on { speaker?.end() }
        listening = on
        level = 0
    }

    func sessionAudio(_ pcm: [Int16]) {
        speaker?.play(pcm)
        level = Radio.loudness(pcm)
    }

    func sessionTalkCut() {
        mic.stop()
        talking = false
        lettingGo = false
        level = 0
    }

    func sessionClosed(peerLeft: Bool) {
        let who = peer
        if peerLeft { goHome((who.isEmpty ? "The other phone" : who) + " left the channel.") }
        else if asHost { startHost(why: who.isEmpty ? nil : "Connection Lost, Waiting For \(who)") }
        else if !who.isEmpty {
            rejoin = who
            startJoin()
        }
        else if rejoin != nil { startJoinSoon() }
        else { goHome("Could not connect. Move closer and try again.") }
    }

    func sessionWrongVersion() {
        // Leave the session's own call stack before tearing it down.
        DispatchQueue.main.async {
            self.goHome("The two phones have different versions of Over Over. Install the same one on both.")
        }
    }

    func beginTalk() {
        if lettingGo { finishTalk() }
        guard let s = session, !talking else { return }
        micBusy = false
        guard s.startTalk() else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let ok = mic.start { [weak self] pcm in
            guard let self = self, self.session === s else { return }
            s.sendAudio(pcm)
            if self.talking { self.level = Radio.loudness(pcm) }
        }
        guard ok else {
            s.stopTalk()
            micBusy = true
            return
        }
        talking = true
    }

    func endTalk() {
        guard talking, !lettingGo else { return }
        lettingGo = true
        // The iPhone hands over sound in 0.1 second pieces; wait for the last one so words are not clipped.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { if self.lettingGo { self.finishTalk() } }
    }

    private func finishTalk() {
        lettingGo = false
        talking = false
        level = 0
        mic.stop()
        session?.stopTalk()
    }

    private static func loudness(_ pcm: [Int16]) -> CGFloat {
        var sum = 0.0
        for i in stride(from: 0, to: pcm.count, by: 4) { sum += Double(pcm[i]) * Double(pcm[i]) }
        return CGFloat(min(1, (sum / Double(max(1, pcm.count / 4))).squareRoot() / 5000))
    }

    // MARK: Ending

    func goHome(_ message: String? = nil, settings: Bool = false) {
        hangUp()
        rejoin = nil
        notice = message
        offerSettings = settings
        show(.home)
    }

    /// Ends whatever is running and tells the other phone if a conversation was open.
    private func hangUp() {
        mic.stop()
        talking = false
        listening = false
        lettingGo = false
        level = 0
        peer = ""
        host.stop()
        let j = joiner
        joiner = nil
        speaker?.quit()
        speaker = nil
        if let s = session {
            session = nil
            s.leave()
            Sound.deactivate()
            // The goodbye message needs a moment before the radio link goes down.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { j?.stop() }
        } else {
            j?.stop()
        }
    }
}
