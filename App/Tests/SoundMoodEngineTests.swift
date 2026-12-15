import EditorCore
import XCTest
@testable import Editor

/// Sound moods and the resonant filters through the engine's effect units (the same path the tap runs).
final class SoundMoodEngineTests: XCTestCase {
    private let format = AudioFormat(sampleRate: 48_000, channels: 2, maxFrames: 512)

    /// A sine through one effect unit, in blocks of 512; the level (peak) of the last 0.2 s.
    private func peak(_ effect: AudioEffect, frequency: Double, seconds: Double = 0.6) -> Float {
        let unit = AudioEffectUnit(effect, format: format)
        let l = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        let r = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        let channels = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: 2)
        defer { l.deallocate(); r.deallocate(); channels.deallocate() }
        channels[0] = l
        channels[1] = r
        let total = Int(seconds * 48_000), tail = total - 9_600
        var done = 0, out: Float = 0
        while done < total {
            for i in 0..<512 {
                let v = Float(0.5 * sin(2 * Double.pi * frequency * Double(done + i) / 48_000))
                l[i] = v; r[i] = v
            }
            unit.run(at: .zero, channels, count: 2, frames: 512)
            for i in 0..<512 where done + i >= tail { out = max(out, abs(l[i])) }
            done += 512
        }
        return out
    }

    func testEnhanceVoiceProcessesStereoThroughTheTap() {
        let off = AudioEffect(voiceMic: .headset, strength: 0)
        let on = AudioEffect(voiceMic: .headset, strength: 1)
        XCTAssertEqual(peak(off, frequency: 25), 0.5, accuracy: 1e-3)
        XCTAssertLessThan(peak(on, frequency: 25), 0.25)
    }

    func testUnderwaterMufflesThroughTheUnit() {
        let effect = AudioEffect(mood: .underwater)
        XCTAssertLessThan(peak(effect, frequency: 5_000), peak(effect, frequency: 150) * 0.02)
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
