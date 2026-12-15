import EditorCore
import Foundation

// Sound moods (behind a wall, underwater, walkie-talkie, robot…): the core's `SoundMoodProcessor` wrapped as an
// `AudioProcessor`, made with its memory before playback. docs/effects-and-keyframes.md, "Sound moods".

/// Settings: amount, tone, space, character. The amount is glided inside the core (about 15 ms), so keyframes that
/// change it once per stretch don't click.
final class SoundMoodAudioProcessor: AudioProcessor {
    let processor: SoundMoodProcessor

    init(_ format: AudioFormat, mood: SoundMood) {
        processor = SoundMoodProcessor(mood: mood, sampleRate: format.sampleRate, channels: format.channels)
    }

    override func configure(_ v: UnsafePointer<Double>) {
        processor.set(amount: v[0], tone: v[1], space: v[2], character: v[3])
    }

    override func process(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        processor.process(channels, count: count, frames: frames)
    }

    override func reset() { processor.reset() }
}
