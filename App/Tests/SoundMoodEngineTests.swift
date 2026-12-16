import EditorCore
import XCTest
@testable import Editor

/// Sound moods and the resonant filters through the engine's effect units (the same path the tap runs).
final class SoundMoodEngineTests: XCTestCase {
    private let format = AudioFormat(sampleRate: 48_000, channels: 2, maxFrames: 512)

    /// A sine through one effect unit, in blocks of 512; the level (peak) of the last 0.2 s.
    private func peak(_ effect: AudioEffect, frequency: Double, toneOnly: Bool = false) -> Float {
        let unit = AudioEffectUnit(effect, format: format)
        let l = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        let r = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        let channels = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: 2)
        defer { l.deallocate(); r.deallocate(); channels.deallocate() }
        channels[0] = l
        channels[1] = r
        let total = 28_800, tail = total - 9_600
        var sine = 0.0, cosine = 0.0
        var done = 0, out: Float = 0
        while done < total {
            for i in 0..<512 {
                let v = Float(0.5 * sin(2 * Double.pi * frequency * Double(done + i) / 48_000))
                l[i] = v; r[i] = v
            }
            let frames = min(512, total - done)
            unit.run(at: .zero, channels, count: 2, frames: frames)
            for i in 0..<frames where done + i >= tail {
                out = max(out, abs(l[i]))
                if toneOnly {
                    // Exactly 0.2 s spans whole cycles of both probe frequencies.
                    let phase = 2 * Double.pi * frequency * Double(done + i) / 48_000
                    sine += Double(l[i]) * sin(phase)
                    cosine += Double(l[i]) * cos(phase)
                }
            }
            done += frames
        }
        return toneOnly ? Float(2 * hypot(sine, cosine) / Double(total - tail)) : out
    }

    func testEnhanceVoiceProcessesStereoThroughTheTap() {
        let off = AudioEffect(voiceMic: .headset, strength: 0)
        let on = AudioEffect(voiceMic: .headset, strength: 1)
        XCTAssertEqual(peak(off, frequency: 25), 0.5, accuracy: 1e-3)
        XCTAssertLessThan(peak(on, frequency: 25), 0.25)
    }

    func testUnderwaterMufflesThroughTheUnit() {
        let effect = AudioEffect(mood: .underwater)
        // The default mood adds bubbles after filtering. Measure the input tone
        // itself, then check the full output peak with those bubbles disabled.
        let low = peak(effect, frequency: 150, toneOnly: true)
        XCTAssertGreaterThan(low, 0.1)
        XCTAssertLessThan(peak(effect, frequency: 5_000, toneOnly: true), low * 0.02)
        var filter = effect
        filter.parameters["character"] = Animatable(value: 0)
        XCTAssertLessThan(peak(filter, frequency: 5_000), peak(filter, frequency: 150) * 0.02)
        var off = effect
        off.parameters["amount"] = Animatable(value: 0)
        XCTAssertEqual(peak(off, frequency: 5_000), 0.5, accuracy: 1e-3)
    }

    func testLowPassResonanceRingsAtTheCutoff() {
        var flat = AudioEffect(kind: .lowPass)
        flat.parameters["frequency"] = Animatable(value: 1_000)
        var resonant = flat
        resonant.parameters["resonance"] = Animatable(value: 6)
        XCTAssertGreaterThan(peak(resonant, frequency: 1_000), peak(flat, frequency: 1_000) * 4)
        XCTAssertLessThan(peak(flat, frequency: 8_000), 0.5 * 0.03)
    }
}
