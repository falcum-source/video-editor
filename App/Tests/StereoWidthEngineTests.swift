import EditorCore
import XCTest
@testable import Editor

final class StereoWidthEngineTests: XCTestCase {
    /// Left only, opposite polarity, centre, right-heavy and silence.
    private let input: [[Float]] = [[0.5, 0.25, -0.375, 0.25, 0], [0, -0.25, -0.375, 0.5, 0]]

    private func render(_ program: AudioLaneProgram, at time: Time, mono: Bool = false) -> [[Float]] {
        let frames = input[0].count
        let count = mono ? 1 : 2
        let format = AudioFormat(sampleRate: 48_000, channels: count, maxFrames: frames)
        let renderer = AudioLaneRenderer(program, format: format)
        var samples = input.prefix(count).flatMap { $0 }
        samples.withUnsafeMutableBufferPointer { buffer in
            let channels = (0..<count).map { buffer.baseAddress! + $0 * frames }
            renderer.render(channels, count: count, frames: frames, start: time,
                            flicksPerSample: Double(Time.perSecond) / format.sampleRate)
        }
        return (0..<count).map { Array(samples[($0 * frames)..<(($0 + 1) * frames)]) }
    }

    func testClipWidthKeepsCentreAndScalesOnlyStereoDifference() {
        var clip = Clip(mediaID: UUID(), start: .zero, duration: Time(seconds: 1))
        var width = AudioEffect(kind: .stereoWidth)
        func program() -> AudioLaneProgram {
            clip.audioEffects = [width]
            var lane = AudioLaneProgram()
            lane.add(clip)
            return lane
        }
        XCTAssertTrue(program().needsTap)
        XCTAssertEqual(render(program(), at: .zero), input)
        width.parameters["width"] = Animatable(value: 0)
        let centre: [Float] = [0.25, 0, -0.375, 0.375, 0]
        XCTAssertEqual(render(program(), at: .zero), [centre, centre])
        width.parameters["width"] = Animatable(value: 2)
        XCTAssertEqual(render(program(), at: .zero), [[0.75, 0.5, -0.375, 0.125, 0],
                                                     [-0.25, -0.5, -0.375, 0.625, 0]])
        width.enabled = false
        XCTAssertFalse(program().needsTap)
        XCTAssertEqual(render(program(), at: .zero), input)
    }

    func testMixerAutomationLeavesMonoUntouched() {
        var width = AudioEffect(kind: .stereoWidth)
        width.parameters["width"] = Animatable(value: 1, keyframes: [
            Keyframe(time: .zero, value: 0), Keyframe(time: Time(seconds: 2), value: 2)
        ])
        var lane = AudioLaneProgram()
        lane.stages = [.init(effects: [width], gain: 1, pan: 0)]
        XCTAssertTrue(lane.needsTap)
        XCTAssertEqual(render(lane, at: .zero)[0][0], 0.25)
        XCTAssertEqual(render(lane, at: Time(seconds: 1)), input)
        XCTAssertEqual(render(lane, at: Time(seconds: 2))[0][0], 0.75)
        for second in [0.0, 1.0, 2.0] {
            XCTAssertEqual(render(lane, at: Time(seconds: second), mono: true), [input[0]])
        }
    }
}
