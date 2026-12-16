import EditorCore
import XCTest
@testable import Editor

/// The effects tap's mixer stages (track, send, submix and master: MixRouting.swift) on made-up sound.
final class MixStageEngineTests: XCTestCase {
    private let format = AudioFormat(sampleRate: 48_000, channels: 2, maxFrames: 512)

    private func run(_ program: AudioLaneProgram, left: Float, right: Float, frames: Int = 512,
                     start: Time = .zero, rate: Double = 1, mono: Bool = false) -> (left: [Float], right: [Float]) {
        let renderer = AudioLaneRenderer(program, format: format)
        let l = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        let r = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        let channels = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: 2)
        defer { l.deallocate(); r.deallocate(); channels.deallocate() }
        l.initialize(repeating: left, count: frames)
        r.initialize(repeating: right, count: frames)
        channels[0] = l
        channels[1] = r
        renderer.render(channels, count: mono ? 1 : 2, frames: frames, start: start,
                        flicksPerSample: rate * Double(Time.perSecond) / format.sampleRate)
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

    func testAutomationAcrossStagesAtNonzeroTimeAndDoubleSpeed() throws {
        var project = Project(name: "Automation")
        let id = try XCTUnwrap(project.audioTracks.first?.id)
        let bus = project.addSubmix()
        try project.setTrackOutput(id, to: bus.id)
        try project.setTrackVolume(id, to: 0)
        let a = Time(seconds: 2), b = Time(seconds: 3)
        try project.setMixAutomation([(a, 0), (b, 1)], parameter: .volume, strip: .track(id))
        try project.setMixAutomation([(a, -1), (b, 1)], parameter: .pan, strip: .submix(bus.id))
        try project.setMixAutomation([(a, 0.5)], parameter: .volume, strip: .master)
        let track = try XCTUnwrap(project.track(id))
        let start = Time(seconds: 2.49)
        for metered in [false, true] {
            let plan = try XCTUnwrap(AudioPath.plan(project.mixPaths(for: track), track: track, metered: metered).first)
            XCTAssertEqual(plan.rampGain, 1)
            var lane = AudioLaneProgram()
            lane.meters = metered ? AudioMeterBus() : nil
            lane.stages = plan.stages(meters: lane.meters)
            XCTAssertTrue(lane.needsTap)
            let out = run(lane, left: 1, right: 1, start: start, rate: 2)
            for i in [0, 239, 240, 511] {
                let fraction = 0.49 + Double(i) / 24_000
                let pan = Mixer.panGains(2 * fraction - 1)
                XCTAssertEqual(out.left[i], Float(fraction * pan.left * 0.5), accuracy: 1e-6)
                XCTAssertEqual(out.right[i], Float(fraction * pan.right * 0.5), accuracy: 1e-6)
            }
            let mono = run(lane, left: 1, right: 1, start: b, mono: true)
            XCTAssertEqual(mono.left[0], 0.5, accuracy: 1e-6)
        }
    }

    func testUnityToSilenceRampGetsQuieterWithinAndBetweenBlocks() throws {
        var project = Project(name: "Fade")
        let id = try XCTUnwrap(project.audioTracks.first?.id)
        try project.setMixAutomation([(.zero, 1), (Time(seconds: 1), 0)], parameter: .volume, strip: .track(id))
        let track = try XCTUnwrap(project.track(id))
        let plan = try XCTUnwrap(AudioPath.plan(project.mixPaths(for: track), track: track, metered: false).first)
        var lane = AudioLaneProgram()
        lane.stages = plan.stages(meters: nil)
        XCTAssertTrue(lane.needsTap)
        for offset in [0, 12_000, 24_000, 36_000, 47_744] {
            let out = run(lane, left: 1, right: -1, start: Time(seconds: Double(offset) / format.sampleRate))
            for i in out.left.indices {
                let gain = Float(max(0, 1 - Double(offset + i) / format.sampleRate))
                XCTAssertEqual(out.left[i], gain, accuracy: 1e-6)
                XCTAssertEqual(out.right[i], -gain, accuracy: 1e-6)
            }
        }
    }

    func testNeutralFaderStillNeedsTapAndPreFaderSendBypassesItsMoves() throws {
        var project = Project(name: "Sends")
        let id = try XCTUnwrap(project.audioTracks.first?.id)
        let bus = project.addSubmix()
        _ = try project.addSend(from: id, to: bus.id, preFader: true)
        let end = Time(seconds: 1)
        try project.setMixAutomation([(.zero, 1), (end, 0)], parameter: .volume, strip: .track(id))
        let track = try XCTUnwrap(project.track(id))
        let paths = AudioPath.plan(project.mixPaths(for: track), track: track, metered: false)
        XCTAssertEqual(paths.count, 2)
        for path in paths {
            var lane = AudioLaneProgram()
            lane.stages = path.stages(meters: nil)
            let direct = path.path.send == nil
            XCTAssertEqual(lane.needsTap, direct)
            let out = run(lane, left: 1, right: 1, start: end)
            XCTAssertEqual(out.left[0], direct ? 0 : 1)
            XCTAssertEqual(out.right[0], direct ? 0 : 1)
        }
    }

    func testPanAloneRequiresTapOnAnOtherwisePlainExport() throws {
        var project = Project(name: "Pan")
        let id = try XCTUnwrap(project.audioTracks.first?.id)
        let end = Time(seconds: 1)
        try project.setMixAutomation([(.zero, 0), (end, 1)], parameter: .pan, strip: .track(id))
        let track = try XCTUnwrap(project.track(id))
        let plan = try XCTUnwrap(AudioPath.plan(project.mixPaths(for: track), track: track, metered: false).first)
        var lane = AudioLaneProgram()
        lane.stages = plan.stages(meters: nil)
        XCTAssertTrue(lane.needsTap)
        let out = run(lane, left: 1, right: 1, start: end)
        XCTAssertEqual(out.left[0], 0, accuracy: 1e-6)
        XCTAssertEqual(out.right[0], 1)
    }

    func testAutomationMatchesCoreAcrossDenseKeysAndBackwardSeeks() {
        let step = Time.perSecond / 48_000
        let keys = (0..<2_000).map { i in
            Keyframe(time: Time(flicks: Int64(i + 1) * 48 * step), value: Double(i % 13) / 12)
        }
        var gain = Animatable(value: 1, keyframes: keys)
        gain.keyframes[998].easing = .hold
        gain.keyframes[999].easing = .easeInOut
        gain.keyframes[1_000].temporal = KeyframeTemporal(outgoing: .hold)
        gain.keyframes[1_001].temporal = KeyframeTemporal()
        let pan = Animatable(value: 0, keyframes: keys.map { Keyframe(time: $0.time, value: 2 * $0.value - 1) })
        var lane = AudioLaneProgram()
        lane.stages = [.init(effects: [], gain: 1, pan: 0, gainAutomation: gain, panAutomation: pan)]
        let renderer = AudioLaneRenderer(lane, format: format)
        // Reuse the renderer across a backward seek, a forward jump, and
        // buffers crossing the first, last, linear, hold and eased keyframes.
        for offset in [95_807, 0, 47_806] {
            let start = Time(flicks: Int64(offset) * step)
            var left = [Float](repeating: 1, count: 512)
            var right = left
            renderer.reset()
            left.withUnsafeMutableBufferPointer { l in
                right.withUnsafeMutableBufferPointer { r in
                    [l.baseAddress!, r.baseAddress!].withUnsafeBufferPointer { channels in
                        renderer.render(channels.baseAddress!, count: 2, frames: 512, start: start,
                                        flicksPerSample: Double(step))
                    }
                }
            }
            for i in 0..<512 {
                let t = start + Time(flicks: step * Int64(i))
                let volume = Float(gain.value(at: t))
                let balance = Mixer.panGains(pan.value(at: t))
                XCTAssertEqual(left[i], volume * Float(balance.left), accuracy: 1e-6)
                XCTAssertEqual(right[i], volume * Float(balance.right), accuracy: 1e-6)
            }
        }
    }

    func testHeldMixerBlocksStopBeforeTheNextKeyAndKeepEqualEndpointHandles() {
        let step = Double(Time.perSecond) / format.sampleRate * 1.125
        let a = Time(seconds: 1), b = Time(seconds: 2), c = Time(seconds: 3)
        let moving = KeyframeTemporal(outgoing: .bezier, outHandle: TemporalHandle(speed: 1.5))
        let gain = Animatable(value: 1, keyframes: [
            Keyframe(time: a, value: 0.6, easing: .hold),
            Keyframe(time: b, value: 0.85, temporal: moving),
            Keyframe(time: c, value: 0.85, temporal: KeyframeTemporal())
        ])
        let pan = Animatable(value: 0, keyframes: [
            Keyframe(time: a, value: -0.5), Keyframe(time: b, value: -0.5, temporal: KeyframeTemporal(outgoing: .hold)),
            Keyframe(time: c, value: 0.3, temporal: KeyframeTemporal())
        ])
        var lane = AudioLaneProgram()
        lane.stages = [.init(effects: [], gain: 1, pan: 0, gainAutomation: gain, panAutomation: pan)]
        let span = Time(flicks: Int64((511 * step).rounded()))
        // The last sample lies exactly on a jump in the second and fifth blocks.
        for start in [c, b - span, a, Time(seconds: 2.5), c - span, .zero] {
            let samples = run(lane, left: 0.3, right: -0.8, start: start, rate: 1.125)
            for i in samples.left.indices {
                let at = start + Time(flicks: Int64((Double(i) * step).rounded()))
                let g = Float(gain.value(at: at)), balance = Mixer.panGains(pan.value(at: at))
                XCTAssertEqual(samples.left[i], 0.3 * g * Float(balance.left), accuracy: 1e-6)
                XCTAssertEqual(samples.right[i], -0.8 * g * Float(balance.right), accuracy: 1e-6)
            }
        }
    }

    func testALaneWithNothingToDoNeedsNoTap() {
        var program = AudioLaneProgram()
        program.stages = [AudioLaneProgram.Stage(effects: [], gain: 1, pan: 0)]
        XCTAssertFalse(program.needsTap)
    }
}
