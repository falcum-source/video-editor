import EditorCore
import Foundation

// The audio effects that repair a recording: noise reduction, de-esser and hum removal. The maths is the core's
// (SpectralDenoise.swift, DeEssHum.swift), shared with other ports; here it is wrapped as `AudioProcessor`s,
// made with their memory before playback. Noise reduction uses Accelerate's FFT.

/// Setting: amount. The sound comes out one frame late (`SpectralDenoiser.latency`, about 21 ms at 48 kHz): an
/// effects tap can't read ahead, so this delay isn't made up for (well under a video frame at 30 fps).
final class DenoiseProcessor: AudioProcessor {
    let denoiser: SpectralDenoiser

    init(_ format: AudioFormat, profile: NoiseProfile?) {
        let size = SpectralFrames.size(sampleRate: format.sampleRate)
        denoiser = SpectralDenoiser(sampleRate: format.sampleRate, channels: format.channels,
                                    transform: AccelerateFFT(size: size))
        denoiser.setProfile(profile)
    }

    override func configure(_ v: UnsafePointer<Double>) { denoiser.amount = v[0] }

    override func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        denoiser.process(channels, count: count, frames: frames)
    }

    override func reset() { denoiser.reset() }
}

/// Settings: frequency, threshold, range.
final class DeEssProcessor: AudioProcessor {
    let deEsser: DeEsser

    init(_ format: AudioFormat) { deEsser = DeEsser(sampleRate: format.sampleRate, channels: format.channels) }

    override func configure(_ v: UnsafePointer<Double>) { deEsser.set(frequency: v[0], threshold: v[1], range: v[2]) }

    override func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        deEsser.process(channels, count: count, frames: frames)
    }

    override func reset() { deEsser.reset() }
}

/// Settings: frequency, harmonics, amount.
final class DeHumProcessor: AudioProcessor {
    let deHummer: DeHummer

    init(_ format: AudioFormat) { deHummer = DeHummer(sampleRate: format.sampleRate, channels: format.channels) }

    override func configure(_ v: UnsafePointer<Double>) { deHummer.set(frequency: v[0], harmonics: v[1], amount: v[2]) }

    override func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        deHummer.process(channels, count: count, frames: frames)
    }

    override func reset() { deHummer.reset() }
}

/// Uses the same FFT as noise reduction. The original voiceEnhance preset stays separate for older projects.
final class SpeechCleanupProcessor: AudioProcessor {
    private let enhancer: VoiceEnhancer
    private var pendingReset = false

    init(_ format: AudioFormat, effect: AudioEffect) {
        let size = SpectralFrames.size(sampleRate: format.sampleRate)
        enhancer = VoiceEnhancer(mic: effect.voiceMic ?? .general, sampleRate: format.sampleRate,
                                 channels: format.channels, transform: AccelerateFFT(size: size))
        enhancer.setProfile(effect.noiseProfile)
    }

    override func configure(_ v: UnsafePointer<Double>) {
        enhancer.set(strength: v[0])
        // Reset jumps to the configured strength. On a seek this must be the
        // new playhead's value, not the last setting before the jump.
        if pendingReset {
            enhancer.reset()
            pendingReset = false
        }
    }

    override func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        enhancer.process(channels, count: count, frames: frames)
    }

    override func reset() { pendingReset = true }
}
