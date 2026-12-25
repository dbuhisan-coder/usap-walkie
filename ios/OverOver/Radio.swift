import AVFoundation
import Combine
import CoreBluetooth
import UIKit

/// The channel two phones share, and the state behind every screen. Main thread only.
/// Once both are in, it stays open until someone leaves on purpose: a lost link only sets `lost`, and the app
/// keeps trying, for as long as it takes, to get the same phone back.
/// Keep in step with android/src/ph/overover/core/Channel.java, which is covered by tests.
final class Radio: ObservableObject, SessionListener {
    enum Screen { case home, starting, joining, connecting, talk }

    @Published var screen = Screen.home
    /// The link is down but the channel is not. The talk screen stays.
    @Published var lost = false
    @Published var trouble: String?
    @Published var notice: String?
    @Published var offerSettings = false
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
    private let phoneId: [UInt8]

    private var asHost = false
    private var channelId = [UInt8](repeating: 0, count: 8)
    private var partner: [UInt8]?
    private var attempting = false
    private var connecting = false
    private var attemptAt = Date.distantPast
    private var nextTry = Date.distantPast
    private var trying: UUID?
    private var skip: [UUID: Date] = [:]
    private var timer: Timer?
    private var lettingGo = false

    init() {
        name = UserDefaults.standard.string(forKey: "name") ?? UIDevice.current.name
        // A random number made on first use, only to recognize the same phone when it comes back.
        if let saved = UserDefaults.standard.data(forKey: "phone"), saved.count == 8 {
            phoneId = [UInt8](saved)
        } else {
            phoneId = (0..<8).map { _ in UInt8.random(in: 0...255) }
            UserDefaults.standard.set(Data(phoneId), forKey: "phone")
        }
        host.onOpened = { [weak self] channel in self?.open(channel) }
        host.onFailed = { [weak self] message in self?.failed(message) }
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
                    self.leave("Over Over needs the microphone to work. Allow it in Settings.", settings: true)
                    return
                }
                self.start(asHost)
            }
        }
    }

    private func start(_ asHost: Bool) {
        leave()
        self.asHost = asHost
        channelId = asHost ? (0..<8).map { _ in UInt8.random(in: 0...255) } : [UInt8](repeating: 0, count: 8)
        show(asHost ? .starting : .joining)
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        attempt()
    }

    func join(_ f: Joiner.Found) {
        guard screen == .joining, let j = joiner else { return }
        peer = f.name
        connecting = true
        show(.connecting)
        j.connect(f, expect: nil)
    }

    private func show(_ s: Screen) {
        screen = s
        UIApplication.shared.isIdleTimerDisabled = s != .home
    }

    // MARK: Getting linked, and linked again

    private func tick() {
        if screen == .talk { speaker?.keepAlive() }
        guard session == nil, lost || screen == .starting else { return }
        if !attempting {
            if Date() >= nextTry { attempt() }
        } else if !asHost, !connecting, Date().timeIntervalSince(attemptAt) > 240 {
            dropAttempt()
            attempt()
        }
    }

    private func attempt() {
        connecting = false
        attempting = true
        attemptAt = Date()
        nextTry = attemptAt.addingTimeInterval(2.5)
        if asHost {
            host.start(name: myName, channelId: channelId)
            return
        }
        let j = Joiner()
        joiner = j
        j.onList = { [weak self, weak j] list in if self?.joiner === j { self?.found(list) } }
        j.onOpened = { [weak self, weak j] channel in if self?.joiner === j { self?.open(channel) } }
        j.onFailed = { [weak self, weak j] message in if self?.joiner === j { self?.failed(message) } }
        j.onStranger = { [weak self, weak j] in
            guard let self = self, self.joiner === j else { return }
            if let id = self.trying { self.skip[id] = Date().addingTimeInterval(20) }
            self.dropAttempt()
        }
        j.start()
    }

    private func failed(_ message: String) {
        dropAttempt()
        if screen == .talk { trouble = message.contains("Bluetooth") ? message : nil }
        else { leave(message) }
    }

    /// afterGoodbye: the last message needs a moment before the radio link goes down.
    private func dropAttempt(afterGoodbye: Bool = false) {
        attempting = false
        connecting = false
        host.stop()
        let j = joiner
        joiner = nil
        if afterGoodbye { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { j?.stop() } }
        else { j?.stop() }
    }

    private func found(_ list: [Joiner.Found]) {
        if lost { trouble = nil }
        if screen == .joining {
            // Only real news redraws the list, so a row never moves under a finger.
            if list.map({ $0.name }) != phones.map({ $0.name }) || list.map({ $0.id }) != phones.map({ $0.id }) { phones = list }
        } else if lost, !connecting, let j = joiner {
            // Names can arrive shortened or not at all. The channel id decides in the end.
            let known = list.first { f in
                if let until = skip[f.id], Date() < until { return false }
                return peer.hasPrefix(f.name) || f.name.hasPrefix(peer) || f.name == "Phone"
            }
            guard let f = known else { return }
            connecting = true
            trying = f.id
            j.connect(f, expect: channelId)
        }
    }

    private func open(_ channel: CBL2CAPChannel) {
        guard let input = channel.inputStream, let output = channel.outputStream else {
            failed("Could not connect. Try again.")
            return
        }
        if speaker == nil {
            Sound.activate()
            speaker = Speaker()
        }
        let s = Session(input: input, output: output, link: channel, host: asHost,
                        channelId: channelId, phoneId: phoneId, name: myName, listener: self)
        session = s
        s.start()
    }

    func sessionHello(channelId id: [UInt8], phoneId phone: [UInt8], peerName: String) {
        if let known = partner, known != phone || (!asHost && id != channelId) {
            let s = session
            session = nil
            s?.refuse()
            dropAttempt(afterGoodbye: true)
            nextTry = Date().addingTimeInterval(1)
            return
        }
        let again = lost
        if !asHost { channelId = id }
        partner = phone
        peer = peerName.trimmingCharacters(in: .whitespaces).isEmpty ? "The Other Phone" : peerName
        lost = false
        trouble = nil
        notice = nil
        phones = []
        if again { speaker?.cue(backTogether: true) }
        show(.talk)
    }

    func sessionClosed(peerLeft: Bool) {
        if peerLeft {
            leave((partner == nil || peer.isEmpty ? "The other phone" : peer) + " left the channel.")
        } else if partner == nil && !asHost {
            leave("Could not connect. Move closer and try again.")
        } else {
            resume()
        }
    }

    func sessionRefused() {
        // Leave the session's own call stack before tearing it down.
        DispatchQueue.main.async { self.leave("That channel already has two people.") }
    }

    func sessionWrongVersion() {
        DispatchQueue.main.async {
            if self.partner != nil { self.resume() }
            else { self.leave("The two phones have different versions of Over Over. Install the same one on both.") }
        }
    }

    /// The link is gone but the channel is not: look for the same phone right away.
    private func resume() {
        let s = session
        session = nil
        s?.leave()
        dropAttempt()
        quiet()
        if partner != nil {
            if !lost { speaker?.cue(backTogether: false) }
            lost = true
        }
        attempt()
    }

    // MARK: The conversation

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

    func beginTalk() {
        if lettingGo { finishTalk() }
        guard let s = session, !lost, !talking else { return }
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

    private func quiet() {
        mic.stop()
        talking = false
        listening = false
        lettingGo = false
        micBusy = false
        level = 0
    }

    private static func loudness(_ pcm: [Int16]) -> CGFloat {
        var sum = 0.0
        for i in stride(from: 0, to: pcm.count, by: 4) { sum += Double(pcm[i]) * Double(pcm[i]) }
        return CGFloat(min(1, (sum / Double(max(1, pcm.count / 4))).squareRoot() / 5000))
    }

    // MARK: Leaving

    /// The only way out of a channel: this phone, or the other one, chose to leave.
    func leave(_ message: String? = nil, settings: Bool = false) {
        timer?.invalidate()
        timer = nil
        quiet()
        let s = session
        session = nil
        s?.leave()
        dropAttempt(afterGoodbye: s != nil)
        if let voice = speaker {
            voice.quit()
            speaker = nil
            Sound.deactivate()
        }
        partner = nil
        peer = ""
        lost = false
        trouble = nil
        phones = []
        skip = [:]
        nextTry = .distantPast
        notice = message
        offerSettings = settings
        show(.home)
    }
}
