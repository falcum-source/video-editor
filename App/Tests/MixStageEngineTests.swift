import EditorCore
import XCTest
@testable import Editor

/// The effects tap's mixer stages (track, send, submix and master: MixRouting.swift) on made-up sound.
final class MixStageEngineTests: XCTestCase {
    private let format = AudioFormat(sampleRate: 48_000, channels: 2, maxFrames: 512)

    private func run(_ program: AudioLaneProgram, left: Float, right: Float, frames: Int = 512) -> (left: [Float], right: [Float]) {
        let renderer = AudioLaneRenderer(program, format: format)
        let l = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        let r = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        let channels = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: 2)
        defer { l.deallocate(); r.deallocate(); channels.deallocate() }
        l.initialize(repeating: left, count: frames)
        r.initialize(repeating: right, count: frames)
        channels[0] = l
        channels[1] = r
        renderer.render(channels, count: 2, frames: frames, start: .zero,
                        flicksPerSample: Double(Time.perSecond) / format.sampleRate)
        return (Array(UnsafeBufferPointer(start: l, count: frames)), Array(UnsafeBufferPointer(start: r, count: frames)))
    }

    func testStagesRunInOrderAfterTheClips() {
        var limiter = AudioEffect(kind: .limiter)
        limiter.parameters["ceiling"] = Animatable(value: -6)
        var program = AudioLaneProgram()
        // The track: ×2, panned hard right. The master: a limiter at −6 dB, then ×0.5.
        program.stages = [AudioLaneProgram.Stage(effects: [], gain: 2, pan: 1),
                          AudioLaneProgram.Stage(effects: [limiter], gain: 0.5, pan: 0)]
        XCTAssertTrue(program.needsTap)
        let out = run(program, left: 0.4, right: 0.4)
        // Right: 0.8 → limited to 0.501 → 0.251. Had the master's gain come first, the limiter wouldn't have acted.
        XCTAssertEqual(out.right.last!, Float(Mixer.gain(decibels: -6)) * 0.5, accuracy: 1e-3)
        XCTAssertEqual(out.left.last!, 0, accuracy: 1e-6)
    }

    func testItAgreesWithTheCorePath() throws {
        var p = Project(name: "Mix")
        let a1 = p.tracks[1].id
        let bus = p.addSubmix()
        try p.setTrackOutput(a1, to: bus.id)
        try p.setTrackVolume(a1, to: 0.5)
        try p.setTrackPan(a1, to: -0.3)
        try p.setSubmixVolume(bus.id, to: 1.5)
        try p.setSubmixPan(bus.id, to: 0.6)
        try p.setMasterVolume(0.9)
        let path = try XCTUnwrap(p.mixPaths(for: p.track(a1)!).first)
        var expected: [[Float]] = [[0.25], [0.7]]
        path.render(&expected, effect: { _, _ in })

        var program = AudioLaneProgram()
        program.stages = path.stages.map { AudioLaneProgram.Stage(effects: $0.effects, gain: Float($0.gain), pan: $0.pan) }
        let out = run(program, left: 0.25, right: 0.7, frames: 64)
        XCTAssertEqual(out.left[10], expected[0][0], accuracy: 1e-5)
        XCTAssertEqual(out.right[10], expected[1][0], accuracy: 1e-5)
    }

    func testALaneWithNothingToDoNeedsNoTap() {
        var program = AudioLaneProgram()
        program.stages = [AudioLaneProgram.Stage(effects: [], gain: 1, pan: 0)]
        XCTAssertFalse(program.needsTap)
    }
}
