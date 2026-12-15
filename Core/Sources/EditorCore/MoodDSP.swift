import Foundation

// Building blocks for the sound moods (SoundMoods.swift): filters with resonance, soft-clip distortion, a ring
// modulator, a wobble (modulated delay), a tone with an envelope, noise, bubbles, a radio squelch, a comb, an echo,
// a small reverb and a pitch shifter. Pure Swift, so they are tested on Linux and shared with other ports; the
// engine runs them through `SoundMoodProcessor`. Everything takes its memory in `init`: nothing allocates, locks or
// waits while sound plays.

// MARK: Filters

/// The audio EQ cookbook's sections that LoudnessMeter.swift doesn't have (low pass, peak, low shelf), with their
/// resonance (`q`).
public enum MoodFilters {
    @inline(__always)
    static func angle(_ frequency: Double, _ sampleRate: Double) -> Double {
        2 * Double.pi * min(max(frequency, 1), sampleRate * 0.49) / sampleRate
    }

    /// 12 dB per octave low pass. `q` 0.7071 is flat (Butterworth); higher rings at the cutoff (about `q` times
    /// louder there, for `q` above 1.5 or so).
    public static func lowPass(frequency: Double, q: Double = 0.7071, sampleRate: Double) -> BiquadSection {
        let w = angle(frequency, sampleRate)
        let c = cos(w), alpha = sin(w) / (2 * max(q, 0.05)), a0 = 1 + alpha
        return BiquadSection(b0: (1 - c) / 2 / a0, b1: (1 - c) / a0, b2: (1 - c) / 2 / a0,
                             a1: -2 * c / a0, a2: (1 - alpha) / a0)
    }

    /// A bell: `gain` dB at `frequency`, `q` = frequency / bandwidth.
    public static func peak(frequency: Double, q: Double, gain: Double, sampleRate: Double) -> BiquadSection {
        let w = angle(frequency, sampleRate)
        let a = pow(10, gain / 40), alpha = sin(w) / (2 * max(q, 0.05)), c = cos(w)
        let a0 = 1 + alpha / a
        return BiquadSection(b0: (1 + alpha * a) / a0, b1: -2 * c / a0, b2: (1 - alpha * a) / a0,
                             a1: -2 * c / a0, a2: (1 - alpha / a) / a0)
    }

    /// Low shelf, slope 1: `gain` dB below `frequency`.
    public static func lowShelf(frequency: Double, gain: Double, sampleRate: Double) -> BiquadSection {
        let w = angle(frequency, sampleRate)
        let c = cos(w), a = pow(10, gain / 40)
        let s = 2 * sqrt(a) * sin(w) / 2 * sqrt(2.0)
        let a0 = (a + 1) + (a - 1) * c + s
        return BiquadSection(b0: a * ((a + 1) - (a - 1) * c + s) / a0, b1: 2 * a * ((a - 1) - (a + 1) * c) / a0,
                             b2: a * ((a + 1) - (a - 1) * c - s) / a0,
                             a1: -2 * ((a - 1) + (a + 1) * c) / a0, a2: ((a + 1) + (a - 1) * c - s) / a0)
    }
}

// MARK: Shapers and sources

/// Soft-clip distortion: `tanh(drive·x) / tanh(drive)`, so a full-scale peak stays full scale and quiet sound
/// keeps about its level at small drives. `drive` near 0 is nearly clean, 2 warm, 5 and up crunchy.
public enum SoftClip {
    @inline(__always)
    public static func shape(_ x: Double, drive: Double) -> Double {
        guard drive > 1e-3 else { return x }
        return tanh(drive * x) / tanh(drive)
    }
}

/// A sine oscillator: an LFO, a ring modulator's carrier or a steady tone. `next()` gives one sample.
public struct SineOscillator: Sendable {
    public var frequency: Double
    public private(set) var phase: Double
    public let sampleRate: Double

    public init(frequency: Double, sampleRate: Double, phase: Double = 0) {
        self.frequency = frequency; self.sampleRate = sampleRate; self.phase = phase
    }

    @inline(__always)
    public mutating func next() -> Double {
        let out = sin(2 * Double.pi * phase)
        phase += frequency / sampleRate
        if phase >= 1 { phase -= floor(phase) }
        return out
    }

    public mutating func reset(phase: Double = 0) { self.phase = phase }
}

/// Ring modulation: the sound times a sine. `depth` 0 leaves it alone, 1 is the full metallic "robot".
public struct RingModulator: Sendable {
    public var carrier: SineOscillator

    public init(frequency: Double, sampleRate: Double) { carrier = SineOscillator(frequency: frequency, sampleRate: sampleRate) }

    /// The gain for this sample (the same for every channel).
    @inline(__always)
    public mutating func gain(depth: Double) -> Double { 1 - depth + depth * carrier.next() }
}

/// A steady tone whose level follows a target smoothly (an envelope with `attack` and `release` seconds): the
/// ringing in the ears after a flashbang. `next(level:)` gives one sample.
public struct ToneGenerator: Sendable {
    public var oscillator: SineOscillator
    public private(set) var level = 0.0
    private let rise: Double, fall: Double

    public init(frequency: Double, sampleRate: Double, attack: Double = 0.01, release: Double = 0.3) {
        oscillator = SineOscillator(frequency: frequency, sampleRate: sampleRate)
        rise = 1 - exp(-1 / max(attack * sampleRate, 1))
        fall = 1 - exp(-1 / max(release * sampleRate, 1))
    }

    @inline(__always)
    public mutating func next(level target: Double) -> Double {
        level += (target - level) * (target > level ? rise : fall)
        if level < 1e-9 { level = 0 }
        return level * oscillator.next()
    }

    public mutating func reset() { level = 0; oscillator.reset() }
}

/// White noise from a fixed seed (xorshift), so a render is the same every time. −1…1.
public struct NoiseSource: Sendable {
    private var state: UInt32
    private let seed: UInt32

    public init(seed: UInt32 = 0x9E37_79B9) { self.seed = seed == 0 ? 1 : seed; state = self.seed }

    @inline(__always)
    public mutating func nextUnit() -> Double {
        state ^= state << 13; state ^= state >> 17; state ^= state << 5
        return Double(state) / Double(UInt32.max)
    }

    @inline(__always)
    public mutating func next() -> Double { nextUnit() * 2 - 1 }

    public mutating func reset() { state = seed }
}

/// Follows a level: fast up, slow down (seconds to about 63 %).
public struct EnvelopeFollower: Sendable {
    public private(set) var value = 0.0
    private let up: Double, down: Double

    public init(attack: Double, release: Double, sampleRate: Double) {
        up = 1 - exp(-1 / max(attack * sampleRate, 1))
        down = 1 - exp(-1 / max(release * sampleRate, 1))
    }

    @inline(__always)
    public mutating func run(_ x: Double) -> Double {
        let a = abs(x)
        value += (a - value) * (a > value ? up : down)
        if value < 1e-12 { value = 0 }
        return value
    }

    public mutating func reset() { value = 0 }
}

/// Underwater bubbles: now and then a short blip whose pitch rises quickly as it dies away, `rate` a second on
/// average, two at a time at most. −1…1 at `level` 1.
public struct BubbleGenerator: Sendable {
    private struct Voice: Sendable { var phase = 0.0, frequency = 0.0, amplitude = 0.0, age = 0 }
    private var voices = (Voice(), Voice())
    private var noise: NoiseSource
    public let sampleRate: Double
    private let rise: Double, decay: Double, attack: Int, life: Int

    public init(sampleRate: Double, seed: UInt32 = 0x1234_5677) {
        self.sampleRate = sampleRate
        noise = NoiseSource(seed: seed)
        rise = pow(2, 1 / (0.04 * sampleRate))           // an octave up in 40 ms
        decay = exp(-1 / (0.012 * sampleRate))
        attack = max(1, Int(0.002 * sampleRate))
        life = Int(0.06 * sampleRate)
    }

    @inline(__always)
    private func run(_ v: inout Voice) -> Double {
        guard v.age < life else { return 0 }
        let fadeIn = v.age < attack ? Double(v.age) / Double(attack) : 1
        let out = sin(2 * Double.pi * v.phase) * v.amplitude * fadeIn
        v.phase += v.frequency / sampleRate
        if v.phase >= 1 { v.phase -= 1 }
        v.frequency *= rise
        if v.age >= attack { v.amplitude *= decay }
        v.age += 1
        return out
    }

    @inline(__always)
    public mutating func next(rate: Double) -> Double {
        if rate > 0, noise.nextUnit() < rate / sampleRate {
            var fresh = Voice()
            fresh.frequency = 350 + 800 * noise.nextUnit()
            fresh.amplitude = 0.5 + 0.5 * noise.nextUnit()
            if voices.0.age >= life { voices.0 = fresh } else if voices.1.age >= life { voices.1 = fresh }
        }
        var a = voices.0, b = voices.1
        let out = run(&a) + run(&b)
        voices = (a, b)
        return out
    }

    public mutating func reset() {
        voices = (Voice(), Voice())
        voices.0.age = life; voices.1.age = life
        noise.reset()
    }
}

/// A walkie-talkie's squelch: while the sound is there the "carrier" is open (gives 1; it stays open through gaps
/// shorter than 0.15 s, between words); when it closes after at least a quarter of a second, a short burst of noise (`burst`, 0…1, dying away over 0.15 s) like letting go of
/// the talk button.
public struct Squelch: Sendable {
    private var envelope: EnvelopeFollower
    public private(set) var open = 0.0
    private var openFor = 0
    private var holdLeft = 0
    private var burstLeft = 0
    private let threshold = 0.006, minimumOpen: Int, hold: Int, burstLength: Int, smooth: Double

    public init(sampleRate: Double) {
        envelope = EnvelopeFollower(attack: 0.002, release: 0.02, sampleRate: sampleRate)
        minimumOpen = Int(0.25 * sampleRate)
        hold = Int(0.15 * sampleRate)
        burstLength = max(1, Int(0.15 * sampleRate))
        smooth = 1 - exp(-1 / (0.02 * sampleRate))
    }

    /// One sample of the (mono) input: how open the carrier is (0…1) and the burst's level now (0…1).
    @inline(__always)
    public mutating func run(_ x: Double) -> (open: Double, burst: Double) {
        if envelope.run(x) > threshold { holdLeft = hold } else if holdLeft > 0 { holdLeft -= 1 }
        let on = holdLeft > 0
        if on { openFor += 1 } else {
            if openFor >= minimumOpen { burstLeft = burstLength }
            openFor = 0
        }
        open += ((on ? 1 : 0) - open) * smooth
        var burst = 0.0
        if burstLeft > 0 {
            let t = Double(burstLeft) / Double(burstLength)
            burst = t * t
            burstLeft -= 1
        }
        return (open, burst)
    }

    public mutating func reset() { envelope.reset(); open = 0; openFor = 0; holdLeft = 0; burstLeft = 0 }
}

// MARK: Delay lines

/// A delay line per channel read at any (fractional) delay: a wobble or chorus when the delay moves, a comb or an
/// echo with feedback.
public final class MoodDelayLine {
    public let channels: Int
    public let length: Int
    private let memory: UnsafeMutablePointer<Float>
    private var write = 0

    /// `maxSeconds` of memory per channel.
    public init(channels: Int, maxSeconds: Double, sampleRate: Double) {
        self.channels = max(1, channels)
        length = max(4, Int(maxSeconds * sampleRate) + 4)
        memory = .allocate(capacity: self.channels * length)
        memory.initialize(repeating: 0, count: self.channels * length)
    }

    deinit { memory.deallocate() }

    public func reset() { memory.update(repeating: 0, count: channels * length); write = 0 }

    /// What was written `delay` samples ago (1…length − 2), in channel `c`.
    @inline(__always)
    public func read(_ c: Int, delay: Double) -> Double {
        let d = min(max(delay, 1), Double(length - 2))
        var at = Double(write) - d
        if at < 0 { at += Double(length) }
        let i0 = Int(at), frac = at - Double(i0)
        let i1 = i0 + 1 == length ? 0 : i0 + 1
        let line = memory + c * length
        return Double(line[i0]) + (Double(line[i1]) - Double(line[i0])) * frac
    }

    /// Stores this sample of channel `c` (call `advance()` once after every channel's).
    @inline(__always)
    public func put(_ c: Int, _ x: Double) {
        let v = Float(x)
        memory[c * length + write] = abs(v) < 1e-20 ? 0 : v
    }

    @inline(__always)
    public func advance() { write = write + 1 == length ? 0 : write + 1 }
}

/// A pitch shifter that keeps the speed: two read heads sweep through a short delay line at the new speed, each
/// faded in and out (triangle windows half a window apart, which add up to one). Made for voices and effects; it
/// delays the sound by about 25 ms while it shifts. The ratio can change every sample without clicks.
public final class MoodPitchShifter {
    private let line: MoodDelayLine
    private let window: Double
    private var phase = 0.0
    /// Samples written since the last reset (up to two windows): the output fades in over the second window, so a
    /// start from silence doesn't jump when the heads first reach sound.
    private var filled = 0.0

    public init(channels: Int, sampleRate: Double) {
        window = (0.05 * sampleRate).rounded()
        line = MoodDelayLine(channels: channels, maxSeconds: 0.12, sampleRate: sampleRate)
    }

    public func reset() { line.reset(); phase = 0; filled = 0 }

    /// Only remembers a frame (while the shifter isn't heard), so it is ready when it is.
    @inline(__always)
    public func prime(_ frame: UnsafePointer<Double>, count: Int) {
        for c in 0..<min(count, line.channels) { line.put(c, frame[c]) }
        line.advance()
        if filled < 2 * window { filled += 1 }
    }

    /// Shifts one frame in place (`frame[0..<count]`), by `ratio` (2 an octave up).
    @inline(__always)
    public func run(_ frame: UnsafeMutablePointer<Double>, count: Int, ratio: Double) {
        let n = min(count, line.channels)
        prime(frame, count: n)
        let q = phase + 0.5 < 1 ? phase + 0.5 : phase - 0.5
        var g1 = 1 - abs(2 * phase - 1), g2 = 1 - g1
        if filled < 2 * window {
            let fade = max(0, filled - window - 1) / (window - 1)
            g1 *= fade; g2 *= fade
        }
        for c in 0..<n {
            frame[c] = line.read(c, delay: 1 + phase * window) * g1 + line.read(c, delay: 1 + q * window) * g2
        }
        phase += (1 - ratio) / window
        if phase >= 1 { phase -= 1 } else if phase < 0 { phase += 1 }
    }
}

/// A small Schroeder/Freeverb-style reverb (four damped combs and two all-passes per channel, the channels a
/// little apart), with a pre-delay. `run` gives the wet sound of one frame.
public final class MoodReverb {
    private static let combTuning = [1116, 1277, 1422, 1557]
    private static let allpassTuning = [556, 341]
    private static let spread = 23
    private let combs: [MoodDelayLine]
    private let combLengths: [[Double]]
    private let allpasses: [MoodDelayLine]
    private let allpassLengths: [[Double]]
    private let preDelay: MoodDelayLine
    private let stores: UnsafeMutablePointer<Double>
    public let channels: Int
    private var feedback = 0.84, damp = 0.3
    private var preDelaySamples = 1.0
    private let sampleRate: Double

    public init(channels: Int, sampleRate: Double) {
        self.channels = max(1, channels)
        self.sampleRate = sampleRate
        let scale = sampleRate / 44_100
        let n = self.channels
        func lengths(_ tuning: Int) -> [Double] {
            (0..<n).map { c in max(2, (Double(tuning + (c % 2 == 1 ? MoodReverb.spread : 0)) * scale).rounded()) }
        }
        combLengths = MoodReverb.combTuning.map(lengths)
        allpassLengths = MoodReverb.allpassTuning.map(lengths)
        combs = combLengths.map { MoodDelayLine(channels: n, maxSeconds: (($0.max() ?? 2) + 4) / sampleRate, sampleRate: sampleRate) }
        allpasses = allpassLengths.map { MoodDelayLine(channels: n, maxSeconds: (($0.max() ?? 2) + 4) / sampleRate, sampleRate: sampleRate) }
        preDelay = MoodDelayLine(channels: n, maxSeconds: 0.2, sampleRate: sampleRate)
        stores = .allocate(capacity: n * MoodReverb.combTuning.count)
        stores.initialize(repeating: 0, count: n * MoodReverb.combTuning.count)
    }

    deinit { stores.deallocate() }

    /// size 0…1 (how long it rings), damping 0…1 (how dark the tail gets), preDelay ms (0…190).
    public func set(size: Double, damping: Double, preDelayMs: Double) {
        feedback = 0.7 + 0.28 * min(max(size, 0), 1)
        damp = min(max(damping, 0), 0.95)
        preDelaySamples = max(1, min(preDelayMs, 190) / 1000 * sampleRate)
    }

    public func reset() {
        for l in combs { l.reset() }
        for l in allpasses { l.reset() }
        preDelay.reset()
        stores.update(repeating: 0, count: channels * MoodReverb.combTuning.count)
    }

    /// Takes one frame (`input[0..<count]`) and writes the wet sound to `wet[0..<count]` (about the input's level).
    @inline(__always)
    public func run(_ input: UnsafePointer<Double>, _ wet: UnsafeMutablePointer<Double>, count: Int) {
        let n = min(count, channels)
        for c in 0..<n { preDelay.put(c, input[c]) }
        preDelay.advance()
        let combCount = combs.count
        for c in 0..<n {
            let x = preDelay.read(c, delay: preDelaySamples) * 0.06
            var out = 0.0
            for k in 0..<combCount {
                let line = combs[k]
                let y = line.read(c, delay: combLengths[k][c])
                let s = c * combCount + k
                var store = y * (1 - damp) + stores[s] * damp
                if abs(store) < 1e-20 { store = 0 }
                stores[s] = store
                line.put(c, x + store * feedback)
                out += y
            }
            for k in 0..<allpasses.count {
                let line = allpasses[k]
                let b = line.read(c, delay: allpassLengths[k][c])
                line.put(c, out + b * 0.5)
                out = b - out
            }
            wet[c] = out * 2.5
        }
        for l in combs { l.advance() }
        for l in allpasses { l.advance() }
    }
}
