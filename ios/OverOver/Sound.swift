import AVFoundation

enum Sound {
    static func activate() {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        try? s.setPreferredIOBufferDuration(0.02)
        try? s.setActive(true)
    }

    static func deactivate() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// Records only while the button is held. Delivers 40 ms packets on the main thread.
final class Mic {
    private var engine: AVAudioEngine?
    private var run = 0

    func start(_ sink: @escaping ([Int16]) -> Void) -> Bool {
        stop()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let native = input.outputFormat(forBus: 0)
        guard native.sampleRate > 0, native.channelCount > 0,
              let wanted = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Adpcm.rate, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: native, to: wanted) else { return false }
        run += 1
        let mine = run
        var pending: [Int16] = []
        input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(native.sampleRate * 0.04), format: native) { [weak self] buffer, _ in
            let room = AVAudioFrameCount(Double(buffer.frameLength) * Adpcm.rate / native.sampleRate) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: wanted, frameCapacity: room) else { return }
            var given = false
            _ = converter.convert(to: out, error: nil) { _, status in
                if given {
                    status.pointee = .noDataNow
                    return nil
                }
                given = true
                status.pointee = .haveData
                return buffer
            }
            guard let samples = out.int16ChannelData?[0] else { return }
            pending.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(out.frameLength)))
            while pending.count >= Adpcm.frame {
                let packet = Array(pending.prefix(Adpcm.frame))
                pending.removeFirst(Adpcm.frame)
                DispatchQueue.main.async {
                    if self?.run == mine { sink(packet) }
                }
            }
        }
        do {
            engine.prepare()
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            return false
        }
        self.engine = engine
        return true
    }

    func stop() {
        run += 1
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }
}

/// Plays the other person's voice, then a short "over" beep when they let go. Main thread only.
final class Speaker {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: Adpcm.rate, channels: 1)!
    private var waiting = 0
    private var rolling = false
    private var batch = 0           // ignores "played" reports from buffers thrown away by a restart

    init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
    }

    func play(_ pcm: [Int16]) {
        // After a radio hiccup packets arrive in a clump; skip some rather than fall behind.
        guard waiting < 15 else { return }
        schedule(pcm)
        // Holding back four packets (160 ms) rides out uneven Bluetooth timing.
        if !rolling, waiting >= 4 { roll() }
    }

    func end() {
        say(Speaker.over)
    }

    /// A short sound, so a phone in a pocket still tells its owner.
    func cue(backTogether: Bool) { say(backTogether ? Speaker.back : Speaker.lost) }

    /// Running, even silently, is what lets iOS keep the app awake with the screen off.
    func keepAlive() { _ = wake() }

    private func say(_ tone: [Int16]) {
        schedule(tone)
        if !rolling { roll() }
    }

    func quit() {
        player.stop()
        engine.stop()
    }

    private func roll() {
        guard wake() else { return }
        player.play()
        rolling = true
    }

    /// iOS stops the engine whenever the sound route changes, so check before every use.
    private func wake() -> Bool {
        if engine.isRunning { return true }
        do {
            try engine.start()
            return true
        } catch {
            return false
        }
    }

    private func schedule(_ pcm: [Int16]) {
        if !engine.isRunning {
            guard wake() else { return }
            player.stop()
            batch += 1
            waiting = 0
            rolling = false
        }
        guard let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count)),
              let out = b.floatChannelData?[0] else { return }
        b.frameLength = AVAudioFrameCount(pcm.count)
        for i in 0..<pcm.count { out[i] = Float(pcm[i]) / 32768 }
        waiting += 1
        let mine = batch
        player.scheduleBuffer(b, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self = self, self.batch == mine, self.waiting > 0 else { return }
                self.waiting -= 1
                if self.waiting == 0 {
                    self.player.pause()
                    self.rolling = false
                }
            }
        }
    }

    private static let over = tones([1180, 880], each: 0.055)
    private static let lost = tones([620, 460, 340], each: 0.11)
    private static let back = tones([660, 880, 1180], each: 0.11)

    private static func tones(_ hz: [Double], each: Double) -> [Int16] {
        let part = Int(Adpcm.rate * each)
        let n = part * hz.count
        var out = [Int16](repeating: 0, count: n)
        for i in 0..<n {
            let fade = min(1.0, Double(min(i, n - i)) / 160.0)
            let angle = 2.0 * Double.pi * hz[i / part] * Double(i) / Adpcm.rate
            out[i] = Int16(5200.0 * fade * sin(angle))
        }
        return out
    }
}
