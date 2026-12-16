import Foundation
import EditorCore

/// One audio effect of one clip, ready to run: its settings (keyframes included) and its sound processing with the
/// memory it needs, all made before playback. `run` neither allocates nor locks.
final class AudioEffectUnit {
    let kind: AudioEffectKind
    let hasAutomation: Bool
    private let processor: AudioProcessor
    /// In the order of `kind.parameters`.
    private let settings: [Animatable]
    private let ranges: [ClosedRange<Double>]
    private let defaults: [Double]
    private let values: SampleBuffer<Double>

    /// Only one piece plays on each lane at a time. Prepare enough delay
    /// lines and fixed-profile denoisers for the largest simultaneous stack.
    /// The clip's settings, including automation, still belong to its own unit.
    struct ClipPool {
        private enum Slot: Hashable {
            case echo, reverb, pitch, mood(SoundMood), denoise(NoiseProfile)

            init?(_ effect: AudioEffect) {
                switch effect.kind {
                case .delay: self = .echo
                case .reverb: self = .reverb
                case .pitch: self = .pitch
                case .mood: self = .mood(effect.mood ?? .behindWall)
                case .denoise:
                    // reset() retains the followed noise floor. Only a valid
                    // fixed profile completely replaces it. Enhance Voice
                    // also learns hum and long-term level, even with a profile.
                    guard let profile = effect.noiseProfile, profile.isSound else { return nil }
                    self = .denoise(profile)
                default: return nil
                }
            }
        }

        private let format: AudioFormat
        private var processors: [Slot: [AudioProcessor]] = [:]

        private(set) var repairTransform: SpectralTransform?

        init(_ format: AudioFormat) { self.format = format }

        /// One lane runs its effects in series. The FFT plan and scratch can
        /// serve all of them while every adaptive processor owns its history.
        /// Keep this local to the renderer since other taps can run in parallel.
        mutating func independentUnit(_ effect: AudioEffect) -> AudioEffectUnit {
            if repairTransform == nil, effect.kind == .denoise || effect.kind == .enhanceVoice {
                repairTransform = format.makeRepairTransform()
            }
            return AudioEffectUnit(effect, format: format, sharing: nil, transform: repairTransform)
        }

        mutating func chain(_ effects: [AudioEffect], continuing prefix: ArraySlice<AudioEffectUnit>) -> [AudioEffectUnit] {
            var seen: [Slot: Int] = [:]
            return effects.enumerated().map { position, effect in
                if position < prefix.count {
                    // This slot is already playing. Another copy of the same
                    // mood later in the stack needs its own delay line.
                    if let slot = Slot(effect) { seen[slot, default: 0] += 1 }
                    return AudioEffectUnit(effect, format: format, sharing: prefix[prefix.startIndex + position].processor)
                }
                guard let slot = Slot(effect) else { return independentUnit(effect) }
                let index = seen[slot, default: 0]
                seen[slot] = index + 1
                if let pool = processors[slot], index < pool.count {
                    return AudioEffectUnit(effect, format: format, sharing: pool[index])
                }
                let unit = independentUnit(effect)
                processors[slot, default: []].append(unit.processor)
                return unit
            }
        }
    }

    convenience init(_ effect: AudioEffect, format: AudioFormat) {
        self.init(effect, format: format, sharing: nil)
    }

    private init(_ effect: AudioEffect, format: AudioFormat, sharing: AudioProcessor?, transform: SpectralTransform? = nil) {
        kind = effect.kind
        let parameters = effect.kind.parameters
        settings = parameters.map { effect.parameters[$0.key] ?? Animatable(value: $0.defaultValue) }
        hasAutomation = settings.contains { $0.keyframes.count > 1 }
        ranges = parameters.map(\.range)
        defaults = parameters.map(\.defaultValue)
        values = SampleBuffer(parameters.count)
        if let sharing {
            processor = sharing
            return
        }
        switch effect.kind {
        case .equalizer: processor = EqualizerProcessor(format)
        case .highPass: processor = FilterProcessor(format, shape: .highPass)
        case .lowPass: processor = FilterProcessor(format, shape: .lowPass)
        case .compressor: processor = CompressorProcessor(format)
        case .noiseGate: processor = GateProcessor(format)
        case .reverb: processor = ReverbProcessor(format)
        case .delay: processor = DelayProcessor(format)
        case .pitch: processor = PitchProcessor(format)
        case .voiceEnhance: processor = VoiceEnhanceProcessor(format)
        case .enhanceVoice:
            processor = SpeechCleanupProcessor(format, effect: effect, transform: transform ?? format.makeRepairTransform())
        // Noise reduction, de-esser and hum removal: the core's DSP (AudioRepair.swift).
        case .denoise:
            processor = DenoiseProcessor(format, profile: effect.noiseProfile, transform: transform ?? format.makeRepairTransform())
        case .deEss: processor = DeEssProcessor(format)
        case .deHum: processor = DeHumProcessor(format)
        case .limiter: processor = LimiterProcessor(format)
        // Sound moods: the core's chain (SoundMoods.swift, MoodDSP.swift).
        case .mood: processor = SoundMoodAudioProcessor(format, mood: effect.mood ?? .behindWall)
        case .stereoWidth: processor = StereoWidthProcessor()
        }
    }

    func reset() { processor.reset() }

    /// A hold changes at its key on forward playback, and just below the
    /// same key in reverse. Look in the settings' existing sorted arrays.
    func nextKey(from start: Time, through end: Time) -> Time? {
        guard start != end else { return nil }
        var nearest: Time?
        for setting in settings where setting.keyframes.count > 1 {
            let keys = setting.keyframes
            var low = 0, high = keys.count
            while low < high {
                let mid = (low + high) / 2
                if keys[mid].time <= start { low = mid + 1 } else { high = mid }
            }
            if start < end {
                if low < keys.count, keys[low].time <= (nearest ?? end) { nearest = keys[low].time }
            } else if low > 0, keys[low - 1].time > (nearest ?? end) {
                nearest = keys[low - 1].time
            }
        }
        return nearest
    }

    /// Processes `frames` samples of each channel in place, with the settings at a source time of the clip (the
    /// start of this stretch: settings change once per stretch, a few milliseconds).
    func run(at sourceTime: Time, _ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        for j in 0..<settings.count {
            let v = settings[j].value(at: sourceTime)
            values[j] = v.isFinite ? min(max(v, ranges[j].lowerBound), ranges[j].upperBound) : defaults[j]
        }
        processor.configure(UnsafePointer(values.pointer))
        processor.process(channels, count: count, frames: frames)
    }
}

/// The sound processing of one kind of effect. `configure` gets the settings in the order of the kind's
/// `parameters` and only recalculates when they changed.
class AudioProcessor {
    func configure(_ v: UnsafePointer<Double>) {}
    func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {}
    func reset() {}
}

/// Mid/side width: mid = (left + right) / 2 stays, side = (left - right) / 2 is multiplied by the width. Settings:
/// width. A mono sound (one channel) is left alone.
private final class StereoWidthProcessor: AudioProcessor {
    var width: Float = 1

    override func configure(_ v: UnsafePointer<Double>) { width = Float(v[0]) }

    override func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        guard count >= 2, width != 1 else { return }
        let left = channels[0], right = channels[1]
        for i in 0..<frames {
            let mid = (left[i] + right[i]) * 0.5
            let side = (left[i] - right[i]) * 0.5 * width
            left[i] = mid + side
            right[i] = mid - side
        }
    }
}

/// Low shelf at 120 Hz, a bell at the mid frequency, high shelf at 8 kHz. Settings: low, mid, midFrequency, high.
private final class EqualizerProcessor: AudioProcessor {
    let low, mid, high: Biquad
    let sampleRate: Double
    var last = (Double.nan, Double.nan, Double.nan, Double.nan)

    init(_ format: AudioFormat) {
        sampleRate = format.sampleRate
        low = Biquad(channels: format.channels)
        mid = Biquad(channels: format.channels)
        high = Biquad(channels: format.channels)
    }

    override func configure(_ v: UnsafePointer<Double>) {
        guard (v[0], v[1], v[2], v[3]) != last else { return }
        last = (v[0], v[1], v[2], v[3])
        low.coefficients = BiquadCoefficients(.lowShelf, frequency: 120, gain: v[0], sampleRate: sampleRate)
        mid.coefficients = BiquadCoefficients(.peak, frequency: v[2], q: 1, gain: v[1], sampleRate: sampleRate)
        high.coefficients = BiquadCoefficients(.highShelf, frequency: 8000, gain: v[3], sampleRate: sampleRate)
    }

    override func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        for c in 0..<count {
            // A band at 0 dB is left out: it would change nothing.
            if last.0 != 0 { low.process(channels[c], frames: frames, channel: c) }
            if last.1 != 0 { mid.process(channels[c], frames: frames, channel: c) }
            if last.3 != 0 { high.process(channels[c], frames: frames, channel: c) }
        }
    }

    override func reset() { low.reset(); mid.reset(); high.reset() }
}

/// High or low pass, 12 dB per octave. Settings: frequency, resonance (the Q; 0.7071 flat).
private final class FilterProcessor: AudioProcessor {
    let filter: Biquad
    let shape: BiquadCoefficients.Shape
    let sampleRate: Double
    var last = (Double.nan, Double.nan)

    init(_ format: AudioFormat, shape: BiquadCoefficients.Shape) {
        filter = Biquad(channels: format.channels)
        self.shape = shape
        sampleRate = format.sampleRate
    }

    override func configure(_ v: UnsafePointer<Double>) {
        guard (v[0], v[1]) != last else { return }
        last = (v[0], v[1])
        filter.coefficients = BiquadCoefficients(shape, frequency: v[0], q: v[1], sampleRate: sampleRate)
    }

    override func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        for c in 0..<count { filter.process(channels[c], frames: frames, channel: c) }
    }

    override func reset() { filter.reset() }
}

/// Settings: threshold, ratio, attack, release, makeup.
private final class CompressorProcessor: AudioProcessor {
    let compressor: Compressor

    init(_ format: AudioFormat) { compressor = Compressor(sampleRate: format.sampleRate) }

    override func configure(_ v: UnsafePointer<Double>) {
        compressor.set(threshold: v[0], ratio: v[1], attackMs: v[2], releaseMs: v[3], makeup: v[4])
    }

    override func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        compressor.process(channels, count: count, frames: frames)
    }

    override func reset() { compressor.reset() }
}

/// The core's no-delay peak limiter (MixRouting.swift). Settings: gain, ceiling, release.
private final class LimiterProcessor: AudioProcessor {
    let limiter: PeakLimiter

    init(_ format: AudioFormat) { limiter = PeakLimiter(sampleRate: format.sampleRate) }

    override func configure(_ v: UnsafePointer<Double>) {
        limiter.set(ceiling: v[1], releaseMs: v[2], inputGain: v[0])
    }

    override func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        limiter.process(channels, count: count, frames: frames)
    }

    override func reset() { limiter.reset() }
}

/// Setting: threshold.
private final class GateProcessor: AudioProcessor {
    let gate: NoiseGate

    init(_ format: AudioFormat) { gate = NoiseGate(sampleRate: format.sampleRate) }

    override func configure(_ v: UnsafePointer<Double>) { gate.set(threshold: v[0]) }

    override func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        gate.process(channels, count: count, frames: frames)
    }

    override func reset() { gate.reset() }
}

/// Settings: mix, size.
private final class ReverbProcessor: AudioProcessor {
    let reverb: Reverb
    var mix = 0.0

    init(_ format: AudioFormat) { reverb = Reverb(format: format) }

    override func configure(_ v: UnsafePointer<Double>) {
        mix = v[0]
        reverb.set(size: v[1])
    }

    override func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        reverb.process(channels, count: count, frames: frames, mix: mix)
    }

    override func reset() { reverb.reset() }
}

/// Settings: time, feedback, mix.
private final class DelayProcessor: AudioProcessor {
    let delay: Delay
    var feedback = 0.0, mix = 0.0

    init(_ format: AudioFormat) { delay = Delay(format: format) }

    override func configure(_ v: UnsafePointer<Double>) {
        delay.set(milliseconds: v[0])
        feedback = v[1]
        mix = v[2]
    }

    override func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        delay.process(channels, count: count, frames: frames, feedback: feedback, mix: mix)
    }

    override func reset() { delay.reset() }
}

/// Setting: semitones.
private final class PitchProcessor: AudioProcessor {
    let shifter: PitchShifter

    init(_ format: AudioFormat) { shifter = PitchShifter(format: format) }

    override func configure(_ v: UnsafePointer<Double>) { shifter.set(semitones: v[0]) }

    override func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        shifter.process(channels, count: count, frames: frames)
    }

    override func reset() { shifter.reset() }
}

/// One knob for speech: a high pass (80…120 Hz) against rumble, less mud at 300 Hz, more presence at 3.5 kHz and a
/// little air at 10 kHz, then gentle compression with makeup. Setting: amount.
private final class VoiceEnhanceProcessor: AudioProcessor {
    let highPass, mud, presence, air: Biquad
    let compressor: Compressor
    let sampleRate: Double
    var last = Double.nan

    init(_ format: AudioFormat) {
        sampleRate = format.sampleRate
        highPass = Biquad(channels: format.channels)
        mud = Biquad(channels: format.channels)
        presence = Biquad(channels: format.channels)
        air = Biquad(channels: format.channels)
        compressor = Compressor(sampleRate: format.sampleRate)
    }

    override func configure(_ v: UnsafePointer<Double>) {
        let a = v[0]
        guard a != last else { return }
        last = a
        highPass.coefficients = BiquadCoefficients(.highPass, frequency: 80 + 40 * a, sampleRate: sampleRate)
        mud.coefficients = BiquadCoefficients(.peak, frequency: 300, q: 1, gain: -4 * a, sampleRate: sampleRate)
        presence.coefficients = BiquadCoefficients(.peak, frequency: 3500, q: 0.8, gain: 6 * a, sampleRate: sampleRate)
        air.coefficients = BiquadCoefficients(.highShelf, frequency: 10_000, gain: 2 * a, sampleRate: sampleRate)
        let threshold = -(12 + 12 * a), ratio = 1 + 2 * a
        // About half of what the compression takes off at the threshold's level comes back.
        let makeup = -threshold * (1 - 1 / ratio) * 0.5
        compressor.set(threshold: threshold, ratio: ratio, attackMs: 5, releaseMs: 120, makeup: makeup)
    }

    override func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        for c in 0..<count {
            highPass.process(channels[c], frames: frames, channel: c)
            mud.process(channels[c], frames: frames, channel: c)
            presence.process(channels[c], frames: frames, channel: c)
            air.process(channels[c], frames: frames, channel: c)
        }
        compressor.process(channels, count: count, frames: frames)
    }

    override func reset() {
        highPass.reset(); mud.reset(); presence.reset(); air.reset()
        compressor.reset()
    }
}
