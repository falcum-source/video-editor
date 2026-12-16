import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

// Building blocks for the audio effects. Everything here is made (and its memory taken) before the sound starts;
// while it plays nothing allocates, locks or waits, because it runs on the audio thread.

/// What the sound going through a tap looks like.
struct AudioFormat {
    var sampleRate: Double
    /// 1 to `AudioFormat.maxChannels`.
    var channels: Int
    /// The most frames a single call ever brings.
    var maxFrames: Int

    static let maxChannels = 8
}

/// A fixed block of numbers, zeroed, freed with its owner.
final class SampleBuffer<Element: BinaryFloatingPoint> {
    let pointer: UnsafeMutablePointer<Element>
    let count: Int

    init(_ count: Int) {
        self.count = max(1, count)
        pointer = .allocate(capacity: self.count)
        pointer.initialize(repeating: 0, count: self.count)
    }
    deinit { pointer.deallocate() }

    func zero() { pointer.update(repeating: 0, count: count) }
    subscript(i: Int) -> Element {
        get { pointer[i] }
        set { pointer[i] = newValue }
    }
}

enum VectorOps {
    /// `y = y * yGain + x * xGain`, `n` samples.
    static func blend(_ y: UnsafeMutablePointer<Float>, _ yGain: Float, _ x: UnsafePointer<Float>, _ xGain: Float, _ n: Int) {
        guard n > 0 else { return }
        #if canImport(Accelerate)
        var a = yGain, b = xGain
        vDSP_vsmsma(y, 1, &a, x, 1, &b, y, 1, vDSP_Length(n))
        #else
        for i in 0..<n { y[i] = y[i] * yGain + x[i] * xGain }
        #endif
    }

    /// `x *= gain`, `n` samples.
    static func scale(_ x: UnsafeMutablePointer<Float>, _ gain: Float, _ n: Int) {
        guard n > 0 else { return }
        #if canImport(Accelerate)
        var g = gain
        vDSP_vsmul(x, 1, &g, x, 1, vDSP_Length(n))
        #else
        for i in 0..<n { x[i] *= gain }
        #endif
    }

    /// Takes every `stride`th sample from `from` (one channel of interleaved sound) into `to`.
    static func gather(_ from: UnsafePointer<Float>, stride: Int, into to: UnsafeMutablePointer<Float>, _ n: Int) {
        guard n > 0 else { return }
        #if canImport(Accelerate)
        var one: Float = 1
        vDSP_vsmul(from, vDSP_Stride(stride), &one, to, 1, vDSP_Length(n))
        #else
        for i in 0..<n { to[i] = from[i * stride] }
        #endif
    }

    /// Puts `n` samples back as every `stride`th sample of `to`.
    static func scatter(_ from: UnsafePointer<Float>, into to: UnsafeMutablePointer<Float>, stride: Int, _ n: Int) {
        guard n > 0 else { return }
        #if canImport(Accelerate)
        var one: Float = 1
        vDSP_vsmul(from, 1, &one, to, vDSP_Stride(stride), vDSP_Length(n))
        #else
        for i in 0..<n { to[i * stride] = from[i] }
        #endif
    }
}

@inline(__always) func decibelsToGain(_ db: Double) -> Double { pow(10, db / 20) }

/// A smoothing coefficient: how much of the old value is kept each sample to reach ~63 % in `seconds`.
@inline(__always) func smoothing(_ seconds: Double, _ sampleRate: Double) -> Double {
    seconds <= 0 ? 0 : exp(-1 / (seconds * sampleRate))
}

// MARK: Biquad filters (Robert Bristow-Johnson's audio EQ cookbook)

struct BiquadCoefficients: Equatable {
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0

    enum Shape { case lowPass, highPass, peak, lowShelf, highShelf }

    /// `gain` (dB) only counts for peak and shelves. Frequencies are kept below Nyquist.
    init(_ shape: Shape, frequency: Double, q: Double = 0.7071, gain: Double = 0, sampleRate: Double) {
        let f = min(max(frequency, 10), sampleRate * 0.45)
        let w0 = 2 * Double.pi * f / sampleRate
        let cosw = cos(w0), sinw = sin(w0)
        let alpha = sinw / (2 * max(q, 0.05))
        let A = pow(10, gain / 40)
        var b0 = 1.0, b1 = 0.0, b2 = 0.0, a0 = 1.0, a1 = 0.0, a2 = 0.0
        switch shape {
        case .lowPass:
            b0 = (1 - cosw) / 2; b1 = 1 - cosw; b2 = (1 - cosw) / 2
            a0 = 1 + alpha; a1 = -2 * cosw; a2 = 1 - alpha
        case .highPass:
            b0 = (1 + cosw) / 2; b1 = -(1 + cosw); b2 = (1 + cosw) / 2
            a0 = 1 + alpha; a1 = -2 * cosw; a2 = 1 - alpha
        case .peak:
            b0 = 1 + alpha * A; b1 = -2 * cosw; b2 = 1 - alpha * A
            a0 = 1 + alpha / A; a1 = -2 * cosw; a2 = 1 - alpha / A
        case .lowShelf, .highShelf:
            // Shelf slope 1.
            let s = 2 * sqrt(A) * sinw / 2 * sqrt(2.0)
            if shape == .lowShelf {
                b0 = A * ((A + 1) - (A - 1) * cosw + s)
                b1 = 2 * A * ((A - 1) - (A + 1) * cosw)
                b2 = A * ((A + 1) - (A - 1) * cosw - s)
                a0 = (A + 1) + (A - 1) * cosw + s
                a1 = -2 * ((A - 1) + (A + 1) * cosw)
                a2 = (A + 1) + (A - 1) * cosw - s
            } else {
                b0 = A * ((A + 1) + (A - 1) * cosw + s)
                b1 = -2 * A * ((A - 1) + (A + 1) * cosw)
                b2 = A * ((A + 1) + (A - 1) * cosw - s)
                a0 = (A + 1) - (A - 1) * cosw + s
                a1 = 2 * ((A - 1) - (A + 1) * cosw)
                a2 = (A + 1) - (A - 1) * cosw - s
            }
        }
        self.b0 = b0 / a0; self.b1 = b1 / a0; self.b2 = b2 / a0; self.a1 = a1 / a0; self.a2 = a2 / a0
    }

    init() {}
}

/// One biquad with its own memory for every channel (transposed direct form II, in doubles so low frequencies
/// stay clean).
final class Biquad {
    var coefficients = BiquadCoefficients()
    private let z1: SampleBuffer<Double>, z2: SampleBuffer<Double>

    init(channels: Int) {
        z1 = SampleBuffer(channels)
        z2 = SampleBuffer(channels)
    }

    func reset() { z1.zero(); z2.zero() }

    func process(_ x: UnsafeMutablePointer<Float>, frames: Int, channel c: Int) {
        let k = coefficients
        var s1 = z1[c], s2 = z2[c]
        for i in 0..<frames {
            let input = Double(x[i])
            let output = k.b0 * input + s1
            s1 = k.b1 * input - k.a1 * output + s2
            s2 = k.b2 * input - k.a2 * output
            x[i] = Float(output)
        }
        // Tiny leftovers would turn into denormal numbers, which are very slow.
        z1[c] = abs(s1) < 1e-25 ? 0 : s1
        z2[c] = abs(s2) < 1e-25 ? 0 : s2
    }
}

// MARK: Dynamics

/// A feed-forward compressor with a soft knee. Channels are linked (the loudest one decides), so the stereo
/// picture doesn't shift.
final class Compressor {
    private var threshold = -18.0, ratio = 4.0, makeup = 0.0
    private var attack = 0.0, release = 0.0
    /// The gain reduction now, in dB (0 or less).
    private var reduction = 0.0
    private let knee = 6.0
    let sampleRate: Double

    init(sampleRate: Double) { self.sampleRate = sampleRate }

    func set(threshold: Double, ratio: Double, attackMs: Double, releaseMs: Double, makeup: Double) {
        self.threshold = threshold
        self.ratio = max(1, ratio)
        self.makeup = makeup
        attack = smoothing(attackMs / 1000, sampleRate)
        release = smoothing(releaseMs / 1000, sampleRate)
    }

    func reset() { reduction = 0 }

    func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        let slope = 1 / ratio - 1
        for i in 0..<frames {
            var peak: Float = 0
            for c in 0..<count { peak = max(peak, abs(channels[c][i])) }
            let level = 20 * log10(max(Double(peak), 1e-6))
            let over = level - threshold
            let target: Double
            if 2 * over < -knee {
                target = 0
            } else if 2 * abs(over) <= knee {
                let x = over + knee / 2
                target = slope * x * x / (2 * knee)
            } else {
                target = slope * over
            }
            let k = target < reduction ? attack : release
            reduction = target + k * (reduction - target)
            let gain = Float(decibelsToGain(reduction + makeup))
            for c in 0..<count { channels[c][i] *= gain }
        }
        if abs(reduction) < 1e-9 { reduction = 0 }
    }
}

/// Silences sound quieter than a threshold: opens at once, closes softly after a short hold, with 6 dB between
/// opening and closing so it doesn't flutter.
final class NoiseGate {
    private var open = 0.0, close = 0.0
    private var level = 0.0, gain = 0.0
    private var held = 0
    private var isOpen = false
    private let fall: Double, opening: Double, closing: Double
    private let hold: Int

    init(sampleRate: Double) {
        fall = smoothing(0.02, sampleRate)
        opening = 1 - smoothing(0.001, sampleRate)
        closing = 1 - smoothing(0.06, sampleRate)
        hold = Int(0.05 * sampleRate)
    }

    func set(threshold: Double) {
        open = decibelsToGain(threshold)
        close = open * 0.5
    }

    func reset() { level = 0; gain = 0; held = 0; isOpen = false }

    func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        for i in 0..<frames {
            var peak: Float = 0
            for c in 0..<count { peak = max(peak, abs(channels[c][i])) }
            let p = Double(peak)
            level = p > level ? p : level * fall
            if level >= open {
                isOpen = true
                held = hold
            } else if level < close {
                if held > 0 { held -= 1 } else { isOpen = false }
            }
            let target = isOpen ? 1.0 : 0.0
            gain += (target - gain) * (isOpen ? opening : closing)
            let g = Float(gain)
            for c in 0..<count { channels[c][i] *= g }
        }
        if gain < 1e-9 { gain = 0 }
    }
}

// MARK: Time-based effects

/// Freeverb (Jezar's public-domain design): eight damped comb filters and four all-passes per channel, the
/// channels a little apart for width.
final class Reverb {
    private static let combTuning = [1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617]
    private static let allpassTuning = [556, 441, 341, 225]
    private static let spread = 23
    private static let lineCount = combTuning.count + allpassTuning.count

    // Every line of every channel lives in one block (`memory`); line k of channel c is entry c * lineCount + k
    // of the small tables: where it starts in the block, its length, where it is now, and (combs) its damping
    // filter's memory. Plain pointers, as this loop runs for every sample.
    private let memory: SampleBuffer<Float>
    private let offsets: UnsafeMutablePointer<Int>
    private let lengths: UnsafeMutablePointer<Int>
    private let positions: UnsafeMutablePointer<Int>
    private let stores: SampleBuffer<Float>
    private let wet: SampleBuffer<Float>
    private let maxFrames: Int
    private var feedback: Float = 0.84
    private let damp: Float = 0.2
    let channels: Int

    init(format: AudioFormat) {
        channels = format.channels
        maxFrames = format.maxFrames
        let lines = channels * Reverb.lineCount
        offsets = .allocate(capacity: lines)
        lengths = .allocate(capacity: lines)
        positions = .allocate(capacity: lines)
        positions.initialize(repeating: 0, count: lines)
        let scale = format.sampleRate / 44_100
        var total = 0
        for c in 0..<channels {
            for (k, tuning) in (Reverb.combTuning + Reverb.allpassTuning).enumerated() {
                let length = max(1, Int((Double(tuning + (c % 2 == 1 ? Reverb.spread : 0)) * scale).rounded()))
                (offsets + c * Reverb.lineCount + k).initialize(to: total)
                (lengths + c * Reverb.lineCount + k).initialize(to: length)
                total += length
            }
        }
        memory = SampleBuffer(total)
        stores = SampleBuffer(lines)
        wet = SampleBuffer(channels * format.maxFrames)
    }

    deinit {
        offsets.deallocate()
        lengths.deallocate()
        positions.deallocate()
    }

    func set(size: Double) { feedback = Float(0.7 + 0.28 * min(max(size, 0), 1)) }

    func reset() {
        memory.zero()
        stores.zero()
        positions.update(repeating: 0, count: channels * Reverb.lineCount)
    }

    func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int, mix: Double) {
        let n = min(count, self.channels)
        let combs = Reverb.combTuning.count, all = Reverb.lineCount
        let inputGain: Float = 0.03 / Float(max(n, 1))
        let feedback = self.feedback, damp = self.damp
        let memory = self.memory.pointer, stores = self.stores.pointer, wet = self.wet.pointer
        for i in 0..<frames {
            var input: Float = 0
            for c in 0..<n { input += channels[c][i] }
            input *= inputGain
            for c in 0..<n {
                var out: Float = 0
                let base = c * all
                for k in base..<(base + combs) {
                    let line = memory + offsets[k], at = positions[k]
                    let y = line[at]
                    stores[k] = y * (1 - damp) + stores[k] * damp
                    line[at] = input + stores[k] * feedback
                    positions[k] = at + 1 == lengths[k] ? 0 : at + 1
                    out += y
                }
                for k in (base + combs)..<(base + all) {
                    let line = memory + offsets[k], at = positions[k]
                    let b = line[at]
                    line[at] = out + b * 0.5
                    positions[k] = at + 1 == lengths[k] ? 0 : at + 1
                    out = b - out
                }
                wet[c * maxFrames + i] = out
            }
        }
        for k in 0..<(n * all) where abs(stores[k]) < 1e-20 { stores[k] = 0 }
        for c in 0..<n {
            VectorOps.blend(channels[c], Float(1 - mix), wet + c * maxFrames, Float(3 * mix), frames)
        }
    }
}

/// One fractional position in a circular audio line. A delay just above
/// an integer can put a read just before zero. Wrap the whole sample
/// number rather than adding the line length to a tiny negative fraction.
private struct LineRead {
    let first: Int
    let second: Int
    let blend: Float

    @inline(__always)
    init(write: Int, delay: Double, length: Int) {
        let position = Double(write) - delay
        let sample = Int(position.rounded(.down))
        first = sample < 0 ? sample + length : sample
        second = first + 1 == length ? 0 : first + 1
        blend = Float(position - Double(sample))
    }

    @inline(__always)
    func value(in line: UnsafeMutablePointer<Float>) -> Float {
        let a = line[first]
        return a + (line[second] - a) * blend
    }
}

/// An echo: a delay line per channel with feedback. The time glides to a new setting, so changing it doesn't click.
final class Delay {
    private let lines: [SampleBuffer<Float>]
    private let length: Int
    private var write = 0
    private var current = -1.0, target = 1.0
    private let glide: Double
    private let sampleRate: Double

    init(format: AudioFormat, maxSeconds: Double = 2) {
        sampleRate = format.sampleRate
        let length = Int(maxSeconds * format.sampleRate) + 4
        self.length = length
        lines = (0..<format.channels).map { _ in SampleBuffer(length) }
        glide = 1 - smoothing(0.05, format.sampleRate)
    }

    func set(milliseconds: Double) {
        target = min(max(milliseconds / 1000 * sampleRate, 1), Double(length - 3))
        if current < 0 { current = target }
    }

    func reset() {
        for line in lines { line.zero() }
        write = 0
        // The next block may start at another keyframe or on another
        // recording. Take its configured time before resuming the glide.
        current = -1
    }

    func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int,
                 feedback: Double, mix: Double) {
        let n = min(count, lines.count)
        let fb = Float(feedback), wetGain = Float(mix), dryGain = Float(1 - mix)
        var w = write, d = current < 0 ? target : current
        for i in 0..<frames {
            d += (target - d) * glide
            let read = LineRead(write: w, delay: d, length: length)
            for c in 0..<n {
                let line = lines[c].pointer
                let delayed = read.value(in: line)
                let x = channels[c][i]
                var stored = x + delayed * fb
                if abs(stored) < 1e-20 { stored = 0 }
                line[w] = stored
                channels[c][i] = x * dryGain + delayed * wetGain
            }
            w = w + 1 == length ? 0 : w + 1
        }
        write = w
        current = d
    }
}

/// A simple pitch shifter: two read heads sweep through a short delay line at the new speed, each faded in and out
/// (triangle windows half a window apart, which add up to one). Good for voices and effects; it is not a
/// studio-quality shifter (some warble on sustained notes), and while it shifts it delays the sound by 25 ms on
/// average (up to 50).
final class PitchShifter {
    private let lines: [SampleBuffer<Float>]
    private let length: Int
    private let window: Double
    private var write = 0
    /// Where the first head is in its window, 0..<1.
    private var phase = 0.0
    private var ratio = 1.0

    init(format: AudioFormat) {
        window = (0.05 * format.sampleRate).rounded()
        let length = Int(window) * 2 + 4
        self.length = length
        lines = (0..<format.channels).map { _ in SampleBuffer(length) }
    }

    func set(semitones: Double) { ratio = pow(2, semitones / 12) }

    func reset() {
        for line in lines { line.zero() }
        write = 0
        phase = 0
    }

    func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        let n = min(count, lines.count)
        let step = (1 - ratio) / window
        let bypass = abs(ratio - 1) < 1e-4
        var w = write, p = phase
        for i in 0..<frames {
            for c in 0..<n { lines[c][w] = channels[c][i] }
            if !bypass {
                let q = p + 0.5 < 1 ? p + 0.5 : p - 0.5
                let g1 = Float(1 - abs(2 * p - 1)), g2 = 1 - g1
                let first = LineRead(write: w, delay: p * window, length: length)
                let second = LineRead(write: w, delay: q * window, length: length)
                for c in 0..<n {
                    let line = lines[c].pointer
                    channels[c][i] = first.value(in: line) * g1 + second.value(in: line) * g2
                }
                p += step
                if p >= 1 { p -= 1 } else if p < 0 { p += 1 }
            }
            w = w + 1 == length ? 0 : w + 1
        }
        write = w
        phase = p
    }
}
