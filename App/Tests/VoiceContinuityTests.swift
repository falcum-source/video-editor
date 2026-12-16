import EditorCore
import XCTest
@testable import Editor

final class VoiceContinuityTests: XCTestCase {
    private let mic = MediaItem(name: "Mic", kind: .audio, fileName: "mic.wav", duration: Time(seconds: 0.5), hasAudio: true)

    private func render(_ lane: AudioLaneProgram, input: [Float], block: Int) -> [Float] {
        let format = AudioFormat(sampleRate: 48_000, channels: 2, maxFrames: block)
        let renderer = AudioLaneRenderer(lane, format: format)
        var left = input, right = [Float](repeating: 0, count: input.count)
        let step = Time.perSecond / 48_000
        left.withUnsafeMutableBufferPointer { a in
            right.withUnsafeMutableBufferPointer { b in
                for i in stride(from: 0, to: a.count, by: block) {
                    renderer.render([a.baseAddress! + i, b.baseAddress! + i], count: 2, frames: min(block, a.count - i),
                                    start: Time(flicks: Int64(i) * step), flicksPerSample: Double(step))
                }
            }
        }
        XCTAssertTrue(right.allSatisfy { $0 == 0 }, "No left input should leak to the right")
        return left
    }

    func testBladeCutPreservesVoiceThroughBothBlockSizes() throws {
        var project = Project(name: "Voice")
        project.media = [mic]
        let id = try project.insert(media: mic.id, inTrack: project.audioTracks[0].id, at: .zero).id
        _ = try project.enhanceVoice(id, strength: 0.7)
        var whole = AudioLaneProgram()
        whole.add(try XCTUnwrap(project.clip(id)))
        let halves = try project.split(id, at: Time(seconds: 0.2))
        let left = try XCTUnwrap(project.clip(halves.left)), right = try XCTUnwrap(project.clip(halves.right))
        XCTAssertNotEqual(left.audioEffects.first?.id, right.audioEffects.first?.id)
        var lane = AudioLaneProgram()
        lane.add(left)
        lane.add(right)
        XCTAssertEqual(lane.pieces.count, 1)
        let input = (0..<24_000).map { i in Float(0.45 * sin(Double(i) * Double.pi / 96) + 0.08) }
        let expected = render(whole, input: input, block: 256)
        let cut = Int((left.duration.seconds * 48_000).rounded())
        XCTAssertTrue(expected[cut..<(cut + 1024)].contains { abs($0) > 0.01 })
        for block in [256, 2048] {
            let actual = render(lane, input: input, block: block)
            XCTAssertTrue(zip(expected, actual).allSatisfy { abs($0 - $1) < 0.00001 })
            XCTAssertTrue(actual.allSatisfy { $0.isFinite && abs($0) <= Float(Mixer.gain(decibels: VoiceEnhancer.ceiling)) + 0.00001 })
        }
    }

    func testStaticDryRepairHasNoLatencyButAutomationKeepsItsClock() {
        let voice = AudioEffect(voiceMic: .general, strength: 0)
        var noise = AudioEffect(kind: .denoise)
        noise.parameters["amount"] = Animatable(value: 0)
        var clip = Clip(mediaID: mic.id, start: .zero, duration: mic.duration)
        clip.audioEffects = [voice, noise]
        var lane = AudioLaneProgram()
        lane.add(clip)
        lane.stages = [.init(effects: clip.audioEffects, gain: 1, pan: 0)]
        XCTAssertFalse(lane.needsTap)
        let input: [Float] = [0.3, -0.2, 0, 0.4]
        XCTAssertEqual(render(lane, input: input, block: 2), input)
        clip.audioEffects[0].parameters["strength"] = Animatable(value: 0, keyframes: [
            Keyframe(time: .zero, value: 0), Keyframe(time: Time(seconds: 0.2), value: 0.7)
        ])
        lane.add(clip)
        XCTAssertTrue(lane.needsTap)
        XCTAssertEqual(render(lane, input: input, block: 2), [0, 0, 0, 0])
    }

    func testNeverBridgeStreamSwitchesOrIndependentEdits() {
        let cut = Time(seconds: 0.25)
        var left = Clip(mediaID: mic.id, start: .zero, duration: cut)
        left.audioEffects = [AudioEffect(kind: .denoise)]
        var right = Clip(mediaID: mic.id, start: cut, duration: cut, sourceStart: cut)
        right.audioEffects = [AudioEffect(kind: .denoise)]
        func count(_ stream: Int = 0, edit: (inout Clip) -> Void = { _ in }) -> Int {
            var next = right, lane = AudioLaneProgram()
            edit(&next)
            lane.add(left)
            lane.add(next, stream: stream)
            return lane.pieces.count
        }
        XCTAssertEqual(count(), 1)
        XCTAssertEqual(count(1), 2)
        XCTAssertEqual(count { $0.mediaID = UUID() }, 2)
        XCTAssertEqual(count { $0.sourceStart = .zero }, 2)
        XCTAssertEqual(count { $0.reversed = true }, 2)
        XCTAssertEqual(count { $0.volume = 0.1 }, 2)
        XCTAssertEqual(count { $0.fadeIn = Time(seconds: 0.1) }, 2)
        XCTAssertEqual(count { $0.audioEffects[0].parameters["amount"] = Animatable(value: 0.1) }, 2)
    }
}
