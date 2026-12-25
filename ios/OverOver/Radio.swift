import AVFoundation
import Combine
import CoreBluetooth
import UIKit

/// The channel two phones share, over Bluetooth and Wi-Fi at the same time, and the state behind every screen.
/// The phones meet over Bluetooth. The starter then tells the joiner where to find it on Wi-Fi, and from there both
/// links run side by side. The channel stays open until someone leaves on purpose: losing one link goes unnoticed,
/// and losing both only sets `lost`, where the app keeps trying both, for as long as it takes. Main thread only.
/// Keep in step with android/src/ph/overover/core/Channel.java, which is covered by tests.
final class Radio: ObservableObject, WireListener, TalkListener {
    enum Screen { case home, starting, joining, connecting, talk }

    @Published var screen = Screen.home
    /// Both links are down but the channel is not. The talk screen stays.
    @Published var lost = false
    @Published var bluetooth: Wire?
    @Published var wifi: Wire?
    /// This phone is on Wi-Fi or sharing its hotspot.
    @Published var hasWifi = false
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
    private var talk: Talk?
    private var strangers: [Wire] = []      // links that have not said hello yet
    private let lan = Lan()
    private var speaker: Speaker?
    private let mic = Mic()
    private let phoneId: [UInt8]

    private var asHost = false
    private var channelId = [UInt8](repeating: 0, count: 8)
    private var life: [UInt8] = []
    private var partner: [UInt8]?
    private var partnerLife: [UInt8]?
    private var told: [UInt8] = []          // the last place message, to notice a change of network
    private var place: [[UInt8]] = []       // where the other phone waits on Wi-Fi
    private var placePort: UInt16 = 0
    private var dialing = false
    private var nextDial = Date.distantPast
    private var run = 0                     // changes with every channel, so late events are ignored
    private var attempting = false
    private var connecting = false
    private var attemptAt = Date.distantPast
    private var nextTry = Date.distantPast
    private var trying: UUID?
    private var skip: [UUID: Date] = [:]
    private var timer: Timer?
    private var lettingGo = false
    private var ticks = 0

    init() {
        name = UserDefaults.standard.string(forKey: "name") ?? UIDevice.current.name
        // A random number made on first use, only to recognize the same phone when it comes back.
        if let saved = UserDefaults.standard.data(forKey: "phone"), saved.count == 8 {
            phoneId = [UInt8](saved)
        } else {
            phoneId = (0..<8).map { _ in UInt8.random(in: 0...255) }
            UserDefaults.standard.set(Data(phoneId), forKey: "phone")
        }
        host.onOpened = { [weak self] channel in self?.opened(channel) }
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
        life = (0..<4).map { _ in UInt8.random(in: 0...255) }
        talk = Talk(host: asHost, listener: self)
        if asHost { lan.listen { [weak self] s in self?.greet(.wifi, s.input, s.output, link: nil) } }
        show(asHost ? .starting : .joining)
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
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
        ticks += 1
        if ticks % 8 == 0 {
            let near = !Lan.addresses().isEmpty
            if near != hasWifi { hasWifi = near }
            if screen == .talk { speaker?.keepAlive() }
        }
        talk?.tick()
        keepBluetooth()
        keepWifi()
    }

    private func keepBluetooth() {
        guard bluetooth == nil, !strangers.contains(where: { $0.way == .bluetooth }),
              partner != nil || screen == .starting else { return }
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
        j.onOpened = { [weak self, weak j] channel in if self?.joiner === j { self?.opened(channel) } }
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
        if partner != nil { trouble = message.contains("Bluetooth") ? message : nil }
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
        if trouble != nil { trouble = nil }
        if screen == .joining {
            // Only real news redraws the list, so a row never moves under a finger.
            if list.map({ $0.name }) != phones.map({ $0.name }) || list.map({ $0.id }) != phones.map({ $0.id }) { phones = list }
        } else if partner != nil, !connecting, let j = joiner {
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

    private func opened(_ channel: CBL2CAPChannel) {
        guard let input = channel.inputStream, let output = channel.outputStream else {
            failed("Could not connect. Try again.")
            return
        }
        greet(.bluetooth, input, output, link: channel)
    }

    private func keepWifi() {
        guard partner != nil else { return }
        if asHost {
            // Only look every two seconds: asking for the addresses is not free.
            guard ticks % 8 == 0 else { return }
            let now = placeMessage()
            if now != told {
                told = now
                bluetooth?.send(.place, now)
                wifi?.send(.place, now)
            }
            return
        }
        guard wifi == nil, !strangers.contains(where: { $0.way == .wifi }), !dialing, !place.isEmpty,
              Date() >= nextDial, hasWifi else { return }
        dialing = true
        let mine = run
        Lan.dial(place, port: placePort) { [weak self] streams in
            guard let self = self, self.run == mine else {
                streams?.input.close()
                streams?.output.close()
                return
            }
            self.dialing = false
            self.nextDial = Date().addingTimeInterval(3)
            if let s = streams { self.greet(.wifi, s.input, s.output, link: nil) }
        }
    }

    /// Port (uint16 LE), then 4 bytes per address.
    private func placeMessage() -> [UInt8] {
        let port = lan.port
        let list = port == 0 ? [] : Array(Lan.addresses().prefix(6))
        return [UInt8(port & 255), UInt8(port >> 8)] + list.flatMap { $0 }
    }

    // MARK: Links of both kinds

    private func greet(_ way: Wire.Way, _ input: InputStream, _ output: OutputStream, link: AnyObject?) {
        guard strangers.count < 4 else {
            input.close()
            output.close()
            return
        }
        let w = Wire(way: way, input: input, output: output, link: link, listener: self)
        strangers.append(w)
        w.start(hello: [3] + channelId + phoneId + life + Array(myName.utf8))
    }

    func wire(_ w: Wire, got kind: Wire.Message, _ p: [UInt8]) {
        let known = w === bluetooth || w === wifi
        guard known || strangers.contains(where: { $0 === w }) else { return }
        switch kind {
        case .hello:
            if !known { hello(w, p) }
        case .start, .audio, .stop:
            if known { talk?.receive(kind, p) }
        case .full:
            if w.way == .bluetooth { leave("That channel already has two people.") } else { wireDown(w) }
        case .bye:
            if known { leave(peer + " left the channel.") }
        case .place:
            guard known, !asHost, p.count >= 2 else { return }
            placePort = UInt16(p[0]) | UInt16(p[1]) << 8
            place = stride(from: 2, to: p.count - 3, by: 4).map { Array(p[$0..<($0 + 4)]) }
            nextDial = .distantPast
        case .ping:
            break
        }
    }

    private func hello(_ w: Wire, _ p: [UInt8]) {
        guard p.count >= 21, p[0] == 3 else {
            if partner == nil && w.way == .bluetooth {
                leave("The two phones have different versions of Over Over. Install the same one on both.")
            } else {
                turnAway(w, nil)
            }
            return
        }
        let channel = Array(p[1..<9]), phone = Array(p[9..<17]), itsLife = Array(p[17..<21])
        let who = String(decoding: p[21...], as: UTF8.self).trimmingCharacters(in: .whitespaces)
        // Bluetooth makes the introduction. On Wi-Fi only the phone we already know, in this very channel, gets in.
        let belongs: Bool
        if let known = partner {
            belongs = known == phone && (channel == channelId || (asHost && w.way == .bluetooth))
        } else {
            belongs = w.way == .bluetooth
        }
        guard belongs else {
            turnAway(w, .full)
            return
        }
        if let before = partnerLife, before != itsLife {
            if let b = bluetooth { unplug(b) }
            if let l = wifi { unplug(l) }
            talk?.peerRestarted()
        }
        partnerLife = itsLife
        strangers.removeAll { $0 === w }
        if w.way == .bluetooth {
            if let old = bluetooth { unplug(old) }
            bluetooth = w
        } else {
            if let old = wifi { unplug(old) }
            wifi = w
        }
        talk?.add(w)
        if !asHost { channelId = channel }
        partner = phone
        peer = who.isEmpty ? "The Other Phone" : who
        hasWifi = !Lan.addresses().isEmpty
        if asHost {
            told = placeMessage()
            w.send(.place, told)
        }
        if speaker == nil {
            Sound.activate()
            speaker = Speaker()
        }
        if lost { speaker?.cue(backTogether: true) }
        lost = false
        trouble = nil
        notice = nil
        phones = []
        show(.talk)
    }

    private func unplug(_ w: Wire) {
        w.close()
        talk?.remove(w)
        if w === bluetooth { bluetooth = nil }
        if w === wifi { wifi = nil }
    }

    private func turnAway(_ w: Wire, _ last: Wire.Message?) {
        strangers.removeAll { $0 === w }
        w.close(last)
        guard w.way == .bluetooth else { return }
        dropAttempt(afterGoodbye: last != nil)
        nextTry = Date().addingTimeInterval(1)
    }

    func wireDown(_ w: Wire) {
        if strangers.contains(where: { $0 === w }) {
            strangers.removeAll { $0 === w }
            w.close()
            guard w.way == .bluetooth else { return }
            dropAttempt()
            if partner == nil && !asHost { leave("Could not connect. Move closer and try again.") }
            return
        }
        guard w === bluetooth || w === wifi else { return }
        unplug(w)
        if w.way == .bluetooth { dropAttempt() } else { nextDial = .distantPast }
        if bluetooth == nil, wifi == nil, !lost {
            quiet()
            lost = true
            speaker?.cue(backTogether: false)
        }
    }

    // MARK: The conversation

    func talkPeer(_ on: Bool) {
        if !on { speaker?.end() }
        listening = on
        level = 0
    }

    func talkAudio(_ pcm: [Int16]) {
        speaker?.play(pcm)
        level = Radio.loudness(pcm)
    }

    func talkCut() {
        mic.stop()
        talking = false
        lettingGo = false
        level = 0
    }

    func beginTalk() {
        if lettingGo { finishTalk() }
        guard let t = talk, screen == .talk, !lost, !talking else { return }
        micBusy = false
        guard t.start() else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let ok = mic.start { [weak self] pcm in
            guard let self = self, self.talk === t else { return }
            t.audio(pcm)
            if self.talking { self.level = Radio.loudness(pcm) }
        }
        guard ok else {
            t.stop()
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
        talk?.stop()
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
        run += 1
        let goodbye = bluetooth != nil || wifi != nil
        bluetooth?.close(.bye)
        wifi?.close(.bye)
        bluetooth = nil
        wifi = nil
        for w in strangers { w.close() }
        strangers = []
        talk = nil
        lan.close()
        dropAttempt(afterGoodbye: goodbye)
        if let voice = speaker {
            voice.quit()
            speaker = nil
            Sound.deactivate()
        }
        partner = nil
        partnerLife = nil
        told = []
        place = []
        dialing = false
        nextDial = .distantPast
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
