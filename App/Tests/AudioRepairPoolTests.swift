import EditorCore
import XCTest
@testable import Editor

final class AudioRepairPoolTests: XCTestCase {
    private let format = AudioFormat(sampleRate: 48_000, channels: 2, maxFrames: 257)
    private let cut = Time(seconds: 0.25)

    private func denoise(_ power: Float) -> AudioEffect {
        var effect = AudioEffect(kind: .denoise)
        effect.noiseProfile = NoiseProfile(sampleRate: 44_100, frameSize: 1024,
                                           power: Array(repeating: power, count: 513))
        return effect
    }

    func testTransformIsLazyAndConfinedToOneLane() throws {
        var pool = AudioEffectUnit.ClipPool(format)
        _ = pool.independentUnit(AudioEffect(kind: .compressor))
        XCTAssertNil(pool.repairTransform)
        _ = pool.chain([denoise(0.1)], continuing: [])
        let plan = try XCTUnwrap(pool.repairTransform)
        _ = pool.chain([AudioEffect(voiceMic: .headset, strength: 0.8), AudioEffect(kind: .denoise)], continuing: [])
        _ = pool.independentUnit(denoise(0.3))
        XCTAssertTrue(plan === pool.repairTransform)
        var parallel = AudioEffectUnit.ClipPool(format)
        _ = parallel.chain([denoise(0.1)], continuing: [])
        XCTAssertFalse(plan === (try XCTUnwrap(parallel.repairTransform)))
    }

    /// The right channel has a different fundamental. An FFT scratch buffer
    /// or learned profile leaking between channels will also fail the comparison.
    private func render(_ renderer: AudioLaneRenderer, at start: Time, loud: Bool) -> [Float] {
        let n = 12_000
        let step = Double(Time.perSecond) / format.sampleRate
        func tone(_ frequency: Double) -> [Float] {
            (0..<n).map { i in
                let t = Double(i) / format.sampleRate
                let pitch = (frequency + 53 * t) * (2 * Double.pi * t)
                let voice = sin(pitch) + 0.25 * sin(pitch * 3)
                let hum = cos((loud ? 60 : 50) * (2 * Double.pi * t))
                return Float((loud ? 0.45 : 0.06) * (voice + 0.12 * hum))
            }
        }
        var left = tone(137), right = tone(211)
        left.withUnsafeMutableBufferPointer { a in
            right.withUnsafeMutableBufferPointer { b in
                for i in stride(from: 0, to: n, by: format.maxFrames) {
                    let time = start + Time(flicks: Int64((Double(i) * step).rounded()))
                    renderer.render([a.baseAddress! + i, b.baseAddress! + i], count: 2,
                                    frames: min(format.maxFrames, n - i), start: time, flicksPerSample: step)
                }
            }
        }
        return left + right
    }

    func testSeparateRecordingsKeepAdaptiveHistoryAndProfilesApart() {
        let voice = AudioEffect(voiceMic: .headset, strength: 0.85)
        var profiledVoice = voice
        profiledVoice.noiseProfile = denoise(0.1).noiseProfile
        let adaptive = AudioEffect(kind: .denoise)
        let fixed = denoise(0.1)
        let broken = denoise(-1) // falls back to adaptive noise reduction
        let cases = [([voice], [voice]), ([profiledVoice], [profiledVoice]),
                     ([adaptive], [adaptive]), ([broken], [broken]),
                     ([fixed], [denoise(0.9)]), ([fixed, adaptive, fixed], [fixed, adaptive, fixed])]
        for (index, pair) in cases.enumerated() {
            var a = Clip(mediaID: UUID(), start: .zero, duration: cut)
            var b = Clip(mediaID: UUID(), start: cut, duration: cut)
            a.audioEffects = pair.0
            b.audioEffects = pair.1
            var lane = AudioLaneProgram(), fresh = AudioLaneProgram()
            lane.add(a)
            lane.add(b)
            fresh.add(b)
            let renderer = AudioLaneRenderer(lane, format: format)
            _ = render(renderer, at: .zero, loud: true)
            let actual = render(renderer, at: cut, loud: false)
            let expected = render(AudioLaneRenderer(fresh, format: format), at: cut, loud: false)
            XCTAssertTrue(expected.contains { abs($0) > 0.001 })
            XCTAssertTrue(actual.elementsEqual(expected), "Repair case \(index)")
        }
    }

    func testContinuingPrefixAndMixerNeedIndependentCopiesOfTheSameProfile() {
        let fixed = denoise(0.1)
        var a = Clip(mediaID: UUID(), start: .zero, duration: cut)
        var b = Clip(mediaID: a.mediaID, start: cut, duration: cut, sourceStart: cut)
        a.audioEffects = [fixed]
        b.audioEffects = [fixed, fixed]
        var lane = AudioLaneProgram(), reference = AudioLaneProgram()
        lane.add(a)
        lane.add(b)
        lane.stages = [.init(effects: [fixed], gain: 1, pan: 0)]
        // Move the entire first effect to its own uninterrupted lane. Its
        // output feeds the second copy from the cut and the mixer throughout.
        a.duration += cut
        reference.add(a)
        let r = AudioLaneRenderer(lane, format: format)
        let whole = AudioLaneRenderer(reference, format: format)
        let extra = AudioEffectUnit(fixed, format: format)
        let mixer = AudioEffectUnit(fixed, format: format)
        for start in [Time.zero, cut] {
            var expected = render(whole, at: start, loud: start == .zero)
            let n = expected.count / 2
            expected.withUnsafeMutableBufferPointer { data in
                for i in stride(from: 0, to: n, by: format.maxFrames) {
                    let channels = [data.baseAddress! + i, data.baseAddress! + n + i]
                    let frames = min(format.maxFrames, n - i)
                    if start == cut { extra.run(at: .zero, channels, count: 2, frames: frames) }
                    mixer.run(at: .zero, channels, count: 2, frames: frames)
                }
            }
            let actual = render(r, at: start, loud: start == .zero)
            XCTAssertTrue(actual.elementsEqual(expected))
        }
    }
}
