import EditorCore
import XCTest
@testable import Editor

final class MoodContinuityTests: XCTestCase {
    private let format = AudioFormat(sampleRate: 48_000, channels: 2, maxFrames: 512)
    private let step = Time.perSecond / 48_000

    private func render(_ renderer: AudioLaneRenderer, input: [Float], from start: Time = .zero,
                        block: Int = 512) -> [Float] {
        var left = input, right = [Float](repeating: 0, count: input.count)
        left.withUnsafeMutableBufferPointer { a in
            right.withUnsafeMutableBufferPointer { b in
                for i in stride(from: 0, to: a.count, by: block) {
                    renderer.render([a.baseAddress! + i, b.baseAddress! + i], count: 2, frames: min(block, a.count - i),
                                    start: start + Time(flicks: Int64(i) * step), flicksPerSample: Double(step))
                }
            }
        }
        return left
    }

    func testBladePreservesCaveEchoButRepeatingSourceStartsFresh() throws {
        var project = Project(name: "Ambience")
        let file = MediaItem(name: "Hall", kind: .audio, fileName: "mic.wav", duration: Time(seconds: 2), hasAudio: true)
        project.media = [file]
        let id = try project.insert(media: file.id, inTrack: project.audioTracks[0].id, at: .zero).id
        try project.addSoundMood(.cave, to: id)
        var whole = AudioLaneProgram()
        whole.add(try XCTUnwrap(project.clip(id)))
        var input = [Float](repeating: 0, count: 60_000)
        input[40_000] = 1
        let expected = render(AudioLaneRenderer(whole, format: format), input: input)
        // The 320 ms echo falls in the second piece after a cut at one second.
        XCTAssertGreaterThan(expected[55_360], 0.2)
        let split = try project.split(id, at: Time(seconds: 1))
        let left = try XCTUnwrap(project.clip(split.left))
        var right = try XCTUnwrap(project.clip(split.right))
        var joined = AudioLaneProgram()
        joined.add(left)
        joined.add(right)
        XCTAssertEqual(joined.pieces.count, 1)
        let actual = render(AudioLaneRenderer(joined, format: format), input: input, block: 256)
        XCTAssertTrue(zip(expected, actual).allSatisfy { abs($0 - $1) < 0.00001 })
        right.sourceStart = .zero
        var repeated = AudioLaneProgram()
        repeated.add(left)
        repeated.add(right)
        XCTAssertEqual(repeated.pieces.count, 2)
        let separate = render(AudioLaneRenderer(repeated, format: format), input: input)
        XCTAssertTrue(separate[48_000...].allSatisfy { $0 == 0 })
    }

    func testEveryMoodForgetsOtherStreamsAndParameterSettings() {
        let samples = 4096
        let span = Time(flicks: Int64(samples) * step)
        let signal = (0..<samples).map { Float(0.2 * cos(Double($0) / 7)) }
        for mood in SoundMood.allCases {
            var first = Clip(mediaID: UUID(), start: .zero, duration: span)
            first.audioEffects = [AudioEffect(mood: mood)]
            var second = Clip(mediaID: first.mediaID, start: span, duration: span, sourceStart: span)
            second.audioStream = 1
            second.audioEffects = [AudioEffect(mood: mood)]
            second.audioEffects[0].parameters["amount"] = Animatable(value: 0.3)
            var mixed = AudioLaneProgram(), alone = AudioLaneProgram()
            mixed.add(first)
            mixed.add(second, stream: 1)
            alone.add(second, stream: 1)
            let fresh = render(AudioLaneRenderer(alone, format: format), input: signal, from: span)
            let shared = AudioLaneRenderer(mixed, format: format)
            let both = render(shared, input: signal + signal, block: 400)
            XCTAssertTrue(zip(fresh, both.dropFirst(samples)).allSatisfy { abs($0 - $1) < 0.00001 }, mood.rawValue)
            shared.reset()
            let sought = render(shared, input: signal, from: span)
            XCTAssertTrue(zip(fresh, sought).allSatisfy { abs($0 - $1) < 0.00001 }, mood.rawValue)
        }
    }

    func testDryMoodBypassRequiresPermanentlyZeroAmount() {
        var clip = Clip(mediaID: UUID(), start: .zero, duration: Time(seconds: 1))
        clip.audioEffects = [AudioEffect(mood: .cave)]
        clip.audioEffects[0].parameters["amount"] = Animatable(value: 0)
        var lane = AudioLaneProgram()
        lane.add(clip)
        lane.stages = [.init(effects: clip.audioEffects, gain: 1, pan: 0)]
        XCTAssertFalse(lane.needsTap)
        clip.audioEffects[0].parameters["amount"] = Animatable(value: 0, keyframes: [
            Keyframe(time: .zero, value: 0), Keyframe(time: Time(seconds: 0.5), value: 1)
        ])
        lane.add(clip)
        XCTAssertTrue(lane.needsTap)
    }
}
