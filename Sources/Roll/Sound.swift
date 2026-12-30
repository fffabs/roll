import AVFoundation
import AppKit

/// Paper noises, made from filtered noise at launch. There are no recordings in the app.
@MainActor final class Sound {
    var enabled = true { didSet { if !enabled { feedLevel = 0; stop() } } }

    private let engine = AVAudioEngine()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
    private var voices: [AVAudioPlayerNode] = []
    private var next = 0
    private let feed = AVAudioPlayerNode()
    private let feedRate = AVAudioUnitVarispeed()
    private var feedLevel: Float = 0
    private var lastUse = Date.distantPast
    private var ready = false

    private var rips: [AVAudioPCMBuffer] = [], ticks: [AVAudioPCMBuffer] = []
    private var snapB, crumpleB, foldB, thudB, feedB: AVAudioPCMBuffer?

    // MARK: Synthesis

    /// Band-pass noise shaped by an envelope. `grit` breaks it up into separate crackles.
    nonisolated static func paper(_ seconds: Double, low: Float, high: Float, grit: Float, gain: Float, seed: UInt64, _ env: (Float) -> Float) -> [Float] {
        var state = seed | 1
        func rnd() -> Float { state ^= state << 13; state ^= state >> 7; state ^= state << 17; return Float(state % 20_001) / 10_000 - 1 }
        let n = Int(seconds * 44_100)
        var lp: Float = 0, lp2: Float = 0, hp: Float = 0, crack: Float = 1
        let a = 1 - exp(-2 * Float.pi * high / 44_100), b = 1 - exp(-2 * Float.pi * low / 44_100)
        var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            if grit > 0, abs(rnd()) < 0.0009 + 0.004 * (1 - grit) { crack = 0.4 + 0.6 * abs(rnd()) }
            crack *= 1 - 0.0035 * grit
            lp += (rnd() - lp) * a; lp2 += (lp - lp2) * a; hp += (lp2 - hp) * b
            out[i] = (lp2 - hp) * (1 - grit + grit * crack * 1.6) * env(Float(i) / Float(n))
        }
        let peak = max(1e-4, out.map(abs).max() ?? 1)
        return out.map { $0 / peak * gain }
    }

    /// Every sound by name, for listening to or measuring outside the app.
    nonisolated static func library() -> [String: [Float]] {
        var l: [String: [Float]] = [:]
        for i in 0..<5 {
            l["rip\(i)"] = paper(0.075 + 0.012 * Double(i), low: 1500 + Float(i) * 260, high: 8200, grit: 0.75, gain: 0.34, seed: UInt64(911 + i * 77)) { t in min(1, t * 30) * pow(1 - t, 2.2) }
        }
        for i in 0..<3 {
            l["tick\(i)"] = paper(0.035, low: 700, high: 3400, grit: 0, gain: 0.16, seed: UInt64(31 + i * 13)) { t in min(1, t * 20) * pow(1 - t, 4) }
        }
        l["snap"] = paper(0.20, low: 900, high: 7600, grit: 0.6, gain: 0.52, seed: 5) { t in min(1, t * 60) * pow(1 - t, 3.4) }
        l["crumple"] = paper(0.62, low: 800, high: 6800, grit: 0.96, gain: 0.5, seed: 71) { t in sin(.pi * pow(t, 0.7)) * 0.9 + 0.1 * (1 - t) }
        l["fold"] = paper(0.30, low: 600, high: 4600, grit: 0.35, gain: 0.24, seed: 19) { t in pow(sin(.pi * t), 1.6) }
        l["feed"] = paper(1.6, low: 480, high: 3600, grit: 0.12, gain: 0.30, seed: 43) { _ in 1 }
        let n = Int(0.11 * 44_100)
        l["thud"] = (0..<n).map { i in
            let t = Float(i) / 44_100, e = exp(-t * 42) * min(1, t * 900)
            return sin(2 * .pi * (150 * t - 260 * t * t)) * e * 0.34
        }
        return l
    }

    private func buffer(_ s: [Float]) -> AVAudioPCMBuffer? {
        guard let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(s.count)) else { return nil }
        b.frameLength = AVAudioFrameCount(s.count)
        s.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress!, count: s.count) }
        return b
    }

    private func prepare() {
        guard !ready else { return }
        ready = true
        let l = Sound.library()
        rips = (0..<5).compactMap { l["rip\($0)"].flatMap(buffer) }
        ticks = (0..<3).compactMap { l["tick\($0)"].flatMap(buffer) }
        snapB = l["snap"].flatMap(buffer); crumpleB = l["crumple"].flatMap(buffer)
        foldB = l["fold"].flatMap(buffer); thudB = l["thud"].flatMap(buffer)
        if var f = l["feed"] {
            // Cross-fade the ends so the loop has no seam.
            let n = 4000; for i in 0..<n { let t = Float(i) / Float(n); f[i] = f[i] * t + f[f.count - n + i] * (1 - t) }
            f.removeLast(n); feedB = buffer(f)
        }
        for _ in 0..<8 { let v = AVAudioPlayerNode(); engine.attach(v); engine.connect(v, to: engine.mainMixerNode, format: format); voices.append(v) }
        engine.attach(feed); engine.attach(feedRate)
        engine.connect(feed, to: feedRate, format: format); engine.connect(feedRate, to: engine.mainMixerNode, format: format)
        feed.volume = 0
    }

    private func wake() -> Bool {
        guard enabled else { return false }
        prepare(); lastUse = Date()
        if !engine.isRunning {
            do { try engine.start() } catch { return false }
            if let feedB { feed.scheduleBuffer(feedB, at: nil, options: .loops); feed.play() }
        }
        return true
    }
    private func stop() { if engine.isRunning { feed.stop(); voices.forEach { $0.stop() }; engine.stop() } }

    private func play(_ b: AVAudioPCMBuffer?, _ volume: Float = 1) {
        guard wake(), let b else { return }
        let v = voices[next]; next = (next + 1) % voices.count
        v.stop(); v.volume = volume; v.scheduleBuffer(b); v.play()
    }

    // MARK: Cues

    func warmUp() { if enabled { prepare() } }
    func rip() { play(rips.randomElement(), .random(in: 0.7...1)) }
    func tick() { play(ticks.randomElement(), 0.8) }
    func snap() { play(snapB) }
    func crumple() { play(crumpleB) }
    func fold() { play(foldB) }
    func thud(_ v: Float = 1) { play(thudB, v) }
    func paper(speed: Float) { feedLevel = max(feedLevel, min(1, abs(speed) / 1500)) }

    /// Called once per frame: paper sliding follows its speed; the engine sleeps when nothing sounds.
    func frame() {
        if feedLevel > 0.02, wake() {
            feed.volume += (pow(feedLevel, 0.8) * 0.55 - feed.volume) * 0.35
            feedRate.rate = 0.75 + feedLevel * 0.6
        } else if engine.isRunning { feed.volume *= 0.72 }
        feedLevel = 0
    }
    /// Called when the display link stops.
    func rest() {
        feed.volume = 0
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, Date().timeIntervalSince(self.lastUse) > 1.4 else { return }
            self.stop()
        }
    }
}
