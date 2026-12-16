import EditorCore
import XCTest
@testable import Editor

final class MixerMonitorTests: XCTestCase {
    private let format = AudioFormat(sampleRate: 48_000, channels: 2, maxFrames: 256)

    private func make(_ path: AudioPath, _ bus: AudioMeterBus?) -> AudioLaneRenderer {
        var lane = AudioLaneProgram()
        lane.meters = bus
        lane.stages = path.stages(meters: bus)
        return AudioLaneRenderer(lane, format: format)
    }

    private func render(_ renderer: AudioLaneRenderer, at time: Time = .zero, frames: Int = 256) -> ([Float], [Float]) {
        var l = [Float](repeating: 1, count: frames), r = l
        l.withUnsafeMutableBufferPointer { left in
            r.withUnsafeMutableBufferPointer { right in
                renderer.render([left.baseAddress!, right.baseAddress!], count: 2, frames: frames, start: time,
                                flicksPerSample: Double(Time.perSecond) / renderer.format.sampleRate)
            }
        }
        return (l, r)
    }

    func testTouchFadeSurvivesShortBuffersRapidRetargetsAndStripChanges() {
        let strip = MixStrip.track(UUID())
        for rate in [44_100, 48_000, 96_000] {
            for automated in [false, true] {
                func run(_ block: Int) -> [Float] {
                    let bus = AudioMeterBus()
                    let token = bus.monitor.begin()
                    let curve = Animatable(value: 1, keyframes: [
                        Keyframe(time: .zero, value: 1), Keyframe(time: Time(seconds: 0.02), value: 0.5)
                    ])
                    var lane = AudioLaneProgram()
                    lane.meters = bus
                    lane.stages = [.init(effects: [], gain: 1, pan: 0,
                                         gainAutomation: automated ? curve : nil, liveStrip: strip),
                                   .init(effects: [], gain: 1, pan: 0, liveStrip: .master)]
                    let format = AudioFormat(sampleRate: Double(rate), channels: 2, maxFrames: 256)
                    let renderer = AudioLaneRenderer(lane, format: format)
                    var left: [Float] = [], right: [Float] = []
                    func play(to end: Int) {
                        while left.count < end {
                            let at = Time(seconds: Double(left.count) / Double(rate))
                            let value = render(renderer, at: at, frames: min(block, end - left.count))
                            left += value.0
                            right += value.1
                        }
                    }
                    bus.monitor.set(0, strip: strip, parameter: .volume, token: token)
                    play(to: 15)
                    bus.monitor.set(1, strip: strip, parameter: .pan, token: token)
                    play(to: 29)
                    bus.monitor.set(0.25, strip: .master, parameter: .volume, token: token)
                    play(to: 70)
                    bus.monitor.end(token)
                    play(to: 320)
                    // Even the first 15-sample callback follows the full fade.
                    XCTAssertEqual(left[0], 1 - 1 / Float(Int(Double(rate) * 0.002)), accuracy: 1e-6)
                    return left + right
                }
                let whole = run(256)
                for block in [1, 16, 63] {
                    let split = run(block)
                    let error = zip(split, whole).map { abs($0 - $1) }.max() ?? 1
                    XCTAssertLessThan(error, 0.00001, "\(rate) Hz, \(block) frames")
                }
            }
        }
    }

    func testSeekDiscardsUnfinishedReturnFromTouch() {
        let bus = AudioMeterBus()
        var lane = AudioLaneProgram()
        lane.meters = bus
        lane.stages = [.init(effects: [], gain: 1, pan: 0, liveStrip: .master)]
        let renderer = AudioLaneRenderer(lane, format: format)
        let token = bus.monitor.begin()
        bus.monitor.set(0, strip: .master, parameter: .volume, token: token)
        _ = render(renderer)
        bus.monitor.end(token)
        XCTAssertLessThan(render(renderer, frames: 8).0.last ?? 1, 0.1)
        renderer.reset()
        XCTAssertTrue(render(renderer).0.allSatisfy { $0 == 1 })
    }

    func testTouchChangesNextBufferAndCancelReturnsToSavedAutomation() throws {
        var p = Project(name: "Pass")
        let track = p.audioTracks[0]
        let strip = MixStrip.track(track.id)
        try p.setMixAutomation([(.zero, 0.25), (Time(seconds: 1), 0.75)], parameter: .volume, strip: strip)
        try p.setMixAutomation([(.zero, -0.5)], parameter: .pan, strip: strip)
        let bus = AudioMeterBus()
        let path = try XCTUnwrap(AudioPath.plan(p.mixPaths(for: track), track: track, metered: true).first)
        let live = make(path, bus)
        let offline = make(try XCTUnwrap(AudioPath.plan(p.mixPaths(for: track), track: track, metered: false).first), nil)
        var touch = MixerTouch()
        touch.begin(rate: .fps30, strip: strip, parameter: .volume, monitor: bus.monitor)
        touch.record(1, at: .zero)
        let (left, right) = render(live)
        XCTAssertGreaterThan(left[0], 0.25)
        XCTAssertLessThan(left[0], 0.26)
        XCTAssertEqual(left[95], 1)
        XCTAssertEqual(right[95], Float(Mixer.panGains(-0.5).right), accuracy: 0.00001)
        XCTAssertEqual(try XCTUnwrap(bus.take().strips[strip]).channels[0].peak, 0, accuracy: 0.00001)
        XCTAssertEqual(render(offline).0[0], 0.25)
        touch.record(0, at: Time(seconds: 0.1))
        XCTAssertEqual(render(live).0[255], 0)
        touch.cancel()
        let at = Time(seconds: 0.5)
        let resumed = render(live, at: at), stored = render(offline, at: at)
        for i in 95..<256 {
            XCTAssertEqual(resumed.0[i], stored.0[i], accuracy: 0.00001)
            XCTAssertEqual(resumed.1[i], stored.1[i], accuracy: 0.00001)
        }
        XCTAssertNil(touch.finish(at: at, strip: strip, parameter: .volume))
    }

    func testHeldTouchKeepsTheOtherControlMovingThroughTheBlock() throws {
        var project = Project(name: "Hold")
        let track = project.audioTracks[0]
        let strip = MixStrip.track(track.id)
        let end = Time(seconds: 1)
        try project.setMixAutomation([(.zero, 0.1), (end, 0.9)], parameter: .volume, strip: strip)
        try project.setMixAutomation([(.zero, -1), (end, 1)], parameter: .pan, strip: strip)
        let path = try XCTUnwrap(AudioPath.plan(project.mixPaths(for: track), track: track, metered: true).first)
        for parameter in [MixAutomationParameter.volume, .pan] {
            let bus = AudioMeterBus()
            let live = make(path, bus)
            let token = bus.monitor.begin()
            bus.monitor.set(0.35, strip: strip, parameter: parameter, token: token)
            _ = render(live)
            let start = Time(seconds: 0.25)
            let samples = render(live, at: start)
            for i in samples.0.indices {
                let at = start + Time(seconds: Double(i) / format.sampleRate)
                let gain = parameter == .volume ? 0.35 : 0.1 + 0.8 * at.seconds
                let pan = Mixer.panGains(parameter == .pan ? 0.35 : -1 + 2 * at.seconds)
                XCTAssertEqual(samples.0[i], Float(gain * pan.left), accuracy: 1e-6)
                XCTAssertEqual(samples.1[i], Float(gain * pan.right), accuracy: 1e-6)
            }
            bus.monitor.end(token)
            let returned = render(live, at: end)
            XCTAssertEqual(returned.0.last!, 0, accuracy: 1e-6)
            XCTAssertEqual(returned.1.last!, 0.9, accuracy: 1e-6)
        }
    }

    func testDirectPostPreSubmixAndMasterAreIsolated() throws {
        var p = Project(name: "Routing")
        let track = p.audioTracks[0], post = p.addSubmix(), pre = p.addSubmix()
        let preSend = try p.addSend(from: track.id, to: pre.id, preFader: true)
        let postSend = try p.addSend(from: track.id, to: post.id)
        let bus = AudioMeterBus()
        let paths = AudioPath.plan(p.mixPaths(for: track), track: track, metered: true, sends: [preSend, postSend])
        XCTAssertEqual(paths.count, 3)
        let token = bus.monitor.begin()
        for path in paths {
            let renderer = make(path, bus)
            bus.monitor.set(0.5, strip: .track(track.id), parameter: .volume, token: token)
            XCTAssertEqual(render(renderer).0[255], path.path.send == preSend.id ? 1 : 0.5)
            bus.monitor.set(1, strip: .track(track.id), parameter: .pan, token: token)
            XCTAssertEqual(render(renderer).0[255], path.path.send == preSend.id ? 1 : 0, accuracy: 0.00001)
            bus.monitor.set(0.2, strip: .submix(pre.id), parameter: .volume, token: token)
            XCTAssertEqual(render(renderer).0[255], path.path.send == preSend.id ? 0.2 : 1, accuracy: 0.00001)
            bus.monitor.set(-1, strip: .submix(post.id), parameter: .pan, token: token)
            XCTAssertEqual(render(renderer).1[255], path.path.send == postSend.id ? 0 : 1, accuracy: 0.00001)
            bus.monitor.set(0.1, strip: .master, parameter: .volume, token: token)
            XCTAssertEqual(render(renderer).0[255], 0.1, accuracy: 0.00001)
        }
        try p.setTrackMuted(track.id, true)
        XCTAssertTrue(p.mixPaths(for: p.audioTracks[0]).isEmpty)
    }

    func testLoopAndLateCancellationCannotOverwriteNewPass() throws {
        let monitor = MixerMonitor()
        let expired = monitor.begin()
        var old = MixerTouch(), next = MixerTouch()
        old.begin(rate: .fps30, strip: .master, parameter: .volume, monitor: monitor)
        old.record(0.4, at: Time(seconds: 1))
        old.record(0.8, at: .zero)
        XCTAssertNil(monitor.read(previous: nil))
        next.begin(rate: .fps30, strip: .master, parameter: .volume, monitor: monitor)
        next.record(0.6, at: .zero)
        old.cancel()
        monitor.set(0.2, strip: .master, parameter: .volume, token: expired)
        monitor.end(expired)
        XCTAssertEqual(monitor.read(previous: nil)?.amount, 0.6)
        XCTAssertEqual(next.finish(at: .zero, strip: .master, parameter: .volume)?.first?.value, 0.6)
        XCTAssertNil(monitor.read(previous: nil))
    }

    func testZeroTrackTouchCannotRaisePreFaderSendOrBypassMuteAndSolo() throws {
        var p = Project(name: "Silent routes")
        let track = p.audioTracks[0].id
        let other = p.videoTracks[0].id
        let pre = p.addSubmix(), post = p.addSubmix()
        let send = try p.addSend(from: track, to: pre.id, level: 0.25, preFader: true)
        let postSend = try p.addSend(from: track, to: post.id)
        let bus = AudioMeterBus()
        var touch = MixerTouch()
        touch.begin(rate: .fps30, strip: .track(track), parameter: .volume, monitor: bus.monitor)
        touch.record(1, at: .zero)
        for useKeys in [false, true] {
            try p.setTrackVolume(track, to: useKeys ? 1 : 0)
            if useKeys {
                try p.setMixAutomation([(.zero, 0), (Time(seconds: 1), 0)], parameter: .volume, strip: .track(track))
            }
            let lane = try XCTUnwrap(p.track(track))
            let paths = AudioPath.plan(p.mixPaths(for: lane), track: lane, metered: true, sends: [send, postSend])
            XCTAssertEqual(paths.map { $0.path.send }, [send.id])
            let live = make(try XCTUnwrap(paths.first), bus)
            XCTAssertTrue(render(live).0.allSatisfy { $0 == 0.25 })
        }
        try p.setSubmixMuted(pre.id, true)
        XCTAssertTrue(p.mixPaths(for: p.audioTracks[0]).isEmpty)
        try p.setSubmixMuted(pre.id, false)
        try p.setTrackSolo(other, true)
        XCTAssertTrue(p.mixPaths(for: p.audioTracks[0]).isEmpty)
        try p.setTrackSolo(other, false)
        try p.setTrackMuted(track, true)
        XCTAssertTrue(p.mixPaths(for: p.audioTracks[0]).isEmpty)
        touch.cancel()
        XCTAssertNil(bus.monitor.read(previous: nil))
    }

    func testZeroAtPlayheadCanMonitorAndCancelBackToSilence() throws {
        var p = Project(name: "Fade")
        let track = p.audioTracks[0]
        let bus = AudioMeterBus()
        for strip in [MixStrip.track(track.id), .master] {
            try p.setMixAutomation([(.zero, 0), (Time(seconds: 1), 0), (Time(seconds: 2), 1)],
                                   parameter: .volume, strip: strip)
            let path = try XCTUnwrap(AudioPath.plan(p.mixPaths(for: track), track: track, metered: true).first)
            let renderer = make(path, bus)
            XCTAssertTrue(render(renderer).0.allSatisfy { $0 == 0 })
            var touch = MixerTouch()
            touch.begin(rate: .fps30, strip: strip, parameter: .volume, monitor: bus.monitor)
            touch.record(0.8, at: .zero)
            let changed = render(renderer)
            XCTAssertEqual(changed.0[255], 0.8, accuracy: 0.00001)
            touch.cancel()
            XCTAssertTrue(render(renderer).0.dropFirst(96).allSatisfy { $0 == 0 })
            XCTAssertTrue(render(renderer).1.allSatisfy { $0 == 0 })
            try p.clearMixAutomation(parameter: .volume, strip: strip)
        }
    }
}
