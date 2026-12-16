import XCTest
@testable import EditorCore

final class KeyframeEndpointTests: XCTestCase {
    private func trimmed(_ rate: FrameRate, reversed: Bool, ramp: Bool = false) throws -> (Project, Clip) {
        var (p, video, _, _, v1, _) = makeProject()
        p.settings.frameRate = rate
        let start = rate.time(ofFrame: 18)
        let id = try p.insert(media: video, inTrack: v1, at: start).id
        if ramp {
            try p.setSpeedRamp(id, [SpeedKey(time: .zero, speed: 0.72), SpeedKey(time: s(2), speed: 0.1234)])
        } else {
            try p.setSpeed(id, 0.37)
        }
        if reversed { try p.setReversed(id, true) }
        try p.trimStart(id, to: start + rate.time(ofFrame: 7))
        try p.trimEnd(id, to: start + rate.time(ofFrame: 211))
        return (p, try XCTUnwrap(p.clip(id)))
    }

    func testValueEditAtBothEdgesKeepsSourceTimesAndReturnsExactTimelineEdges() throws {
        for rate in [FrameRate.ntsc24, .ntsc30, .ntsc60] {
            for reversed in [false, true] {
                for ramp in [false, true] {
                    var (p, clip) = try trimmed(rate, reversed: reversed, ramp: ramp)
                    let edges = [clip.start, clip.end]
                    for t in edges { try p.setKeyframe(.opacity, of: clip.id, at: t, value: 0.25) }
                    // Adjacent timeline flicks can select the same key. Apply the delta only once.
                    let times = edges + [clip.end - Time(flicks: 1), clip.end]
                    let moved = try p.moveKeyframes(.clip(.opacity), of: clip.id, at: times, by: .zero, valueBy: 0.5)
                    XCTAssertEqual(moved.sorted(), edges)
                    let keys = try XCTUnwrap(p.clip(clip.id)).keyframes.opacity
                    XCTAssertEqual(keys.map(\.time), edges.map { clip.sourceTime(at: $0) }.sorted())
                    XCTAssertEqual(keys.map(\.value), [0.75, 0.75])
                    for step in [-rate.frame, rate.frame] {
                        let before = p
                        XCTAssertThrowsError(try p.moveKeyframes(.clip(.opacity), of: clip.id, at: edges, by: step))
                        XCTAssertEqual(p, before)
                    }
                }
            }
        }
    }

    func testOneSourceFlickBeyondTrimIsNotAnEndpoint() throws {
        for reversed in [false, true] {
            for end in [false, true] {
                var (p, clip) = try trimmed(.ntsc30, reversed: reversed)
                let edge = end ? clip.end : clip.start
                let source = clip.sourceTime(at: edge) + Time(flicks: end != reversed ? 1 : -1)
                let at = try p.located(clip.id)
                p.tracks[at.track].clips[at.clip].keyframes.opacity = [Keyframe(time: source, value: 0.5)]
                let before = p
                XCTAssertThrowsError(try p.moveKeyframes(.clip(.opacity), of: clip.id, at: [edge], by: .zero, valueBy: 0.25))
                XCTAssertEqual(p, before)
            }
        }
    }

    func testReversedMotionPathReturnsEndAndStepsInwardFromThatExactFrame() throws {
        var (p, clip) = try trimmed(.ntsc30, reversed: true)
        for t in [clip.start, clip.end] {
            try p.setKeyframe(.x, of: clip.id, at: t, value: t == clip.start ? 0 : 0.5)
            try p.setKeyframe(.y, of: clip.id, at: t, value: 0)
        }
        try p.setMotionPath(true, of: clip.id)
        let value = try p.moveKeyframes(.clip(.y), of: clip.id, at: [clip.end], by: .zero, valueBy: 0.25)
        XCTAssertEqual(value, [clip.end])
        let step = p.settings.frameRate.frame
        try p.moveKeyframes(.clip(.x), of: clip.id, at: [clip.end], by: -step)
        let keys = try XCTUnwrap(p.clip(clip.id)).keyframes
        XCTAssertEqual(keys.x.first?.time, clip.sourceTime(at: clip.end - step))
        XCTAssertEqual(keys.x.map(\.time), keys.y.map(\.time))
    }

    func testFreezeKeepsItsSinglePositionAtTheStart() throws {
        var (p, clip) = try trimmed(.ntsc30, reversed: true)
        let hold = try p.freezeFrame(at: clip.start, duration: s(1), in: clip.id)
        try p.setKeyframe(.opacity, of: hold.id, at: hold.start, value: 0.25)
        let times = try p.moveKeyframes(.clip(.opacity), of: hold.id, at: [hold.start, hold.end], by: .zero, valueBy: 0.5)
        XCTAssertEqual(times, [hold.start])
        XCTAssertEqual(p.clip(hold.id)?.keyframes.opacity.map(\.value), [0.75])
    }
}
