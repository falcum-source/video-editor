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

    private func render(_ renderer: AudioLaneRenderer, at time: Time = .zero) -> ([Float], [Float]) {
        var l = [Float](repeating: 1, count: 256), r = l
        l.withUnsafeMutableBufferPointer { left in
            r.withUnsafeMutableBufferPointer { right in
                renderer.render([left.baseAddress!, right.baseAddress!], count: 2, frames: 256, start: time,
                                flicksPerSample: Double(Time.perSecond) / format.sampleRate)
            }
        }
        return (l, r)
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
}
