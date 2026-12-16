import EditorCore
import XCTest
@testable import Editor

final class KeyframeGraphWindowTests: XCTestCase {
    private func project() throws -> (Project, UUID) {
        var project = Project(name: "Graph")
        project.settings.frameRate = .fps30
        let media = MediaItem(name: "Source", kind: .video, fileName: "Source.mov", duration: Time(seconds: 12),
                              width: 640, height: 360, frameRate: .fps30)
        project.media = [media]
        let clip = try project.insert(media: media.id, inTrack: project.videoTracks[0].id, at: Time(seconds: 3))
        return (project, clip.id)
    }

    func testTwoHourTimelineResolvesConsecutiveFramesAtEveryPanelWidth() {
        let rate = FrameRate.ntsc60
        let clip = TimeRange(start: Time(seconds: 30), duration: Time(seconds: 7200))
        let center = clip.start + rate.time(ofFrame: 123456) + Time(flicks: 121)
        let detail = KeyframeGraphWindow.focus(center, duration: .zero, in: clip, rate: rate)
        XCTAssertEqual(detail.start, center - rate.frame)
        XCTAssertEqual(detail.end, center + rate.frame)
        for width in [220, 320, 500, 1024] {
            let axes = GraphAxes(size: CGSize(width: width, height: 160), range: detail, bounds: -3...3)
            XCTAssertGreaterThan(axes.x(center) - axes.x(center - rate.frame), 44)
            for instant in [detail.start, center, detail.end] {
                let point = axes.point(instant, 1.3)
                XCTAssertEqual(axes.time(point.x), instant)
                XCTAssertEqual(axes.value(point.y), 1.3, accuracy: 1e-10)
            }
        }
        XCTAssertEqual(KeyframeGraphWindow.focus(clip.end, duration: .zero, in: clip, rate: rate).end, clip.end)
        XCTAssertEqual(KeyframeGraphWindow.focus(clip.start, duration: .zero, in: clip, rate: rate).start, clip.start)
        let single = TimeRange(start: clip.start, duration: rate.frame)
        XCTAssertEqual(KeyframeGraphWindow.focus(center, duration: .zero, in: single, rate: rate), single)
    }

    func testSubframeDragSnapsOnlyOffsetWithoutEscapingWindow() {
        let rate = FrameRate.fps30
        let key = Time(seconds: 3) + rate.frame.scaled(by: 0.65)
        let window = TimeRange(start: Time(seconds: 3), duration: rate.time(ofFrame: 4))
        XCTAssertEqual(KeyframeGraphWindow.offset(from: key, to: window.start, in: window, rate: rate), .zero)
        XCTAssertEqual(KeyframeGraphWindow.offset(from: key, to: window.end, in: window, rate: rate), rate.time(ofFrame: 3))
        XCTAssertEqual(KeyframeGraphWindow.offset(from: key, to: key + rate.frame, in: window, rate: rate), rate.frame)
    }

    func testTrimReverseAndRampMatchActualSourceAtEverySample() throws {
        var (p, id) = try project()
        for (time, value) in [(3.0, 0.0), (6.0, 0.2), (9.0, 0.75), (15.0, 1.0)] {
            try p.setKeyframe(.opacity, of: id, at: Time(seconds: time), value: value)
        }
        try p.trimStart(id, to: Time(seconds: 4))
        try p.trimEnd(id, to: Time(seconds: 13))
        try p.setReversed(id, true)
        try p.setSpeedRamp(id, [SpeedKey(time: .zero, speed: 0.75), SpeedKey(time: Time(seconds: 4), speed: 2)])
        let clip = try XCTUnwrap(p.clip(id))
        let graph = try p.graphSamples(property: .clip(.opacity), clip: id, range: clip.range, count: 65)
        let keys = KeyframeGraphWindow.visible(graph, clip: clip, rate: p.settings.frameRate)
        XCTAssertEqual(keys.map(\.sourceTime), [Time(seconds: 6), Time(seconds: 3)])
        let key = try XCTUnwrap(keys.first)
        XCTAssertNotEqual(key.time, p.settings.frameRate.snap(key.time))
        XCTAssertEqual(clip.sourceTime(at: key.time).flicks, key.sourceTime.flicks, accuracy: 1)
        let range = KeyframeGraphWindow.focus(key.time, duration: .zero, in: clip.range, rate: p.settings.frameRate)
        let zoomed = try p.graphSamples(property: .clip(.opacity), clip: id, range: range, count: 100)
        XCTAssertTrue(zoomed.samples.contains { $0.time == key.time })
        for sample in zoomed.samples {
            XCTAssertEqual(sample.value, clip.value(of: .opacity, at: sample.time), accuracy: 1e-8)
            XCTAssertLessThanOrEqual(sample.speed, 0)
        }
        let step = p.settings.frameRate.frame
        let moved = try p.moveKeyframes(.clip(.opacity), of: id, at: [key.time], by: step, valueBy: 0.5)
        XCTAssertEqual(try XCTUnwrap(moved.first).flicks, (key.time + step).flicks, accuracy: 1)
        XCTAssertEqual(p.clip(id)?.keyframes.opacity.first { $0.value == 1 }?.time, clip.sourceTime(at: key.time + step))
    }

    func testTrimmedNTSCKeysStayReachableInBothDirections() throws {
        for rate in [FrameRate.ntsc24, .ntsc30, .ntsc60] {
            var base = Project(name: "Slow motion")
            base.settings.frameRate = rate
            let media = MediaItem(name: "Source", kind: .video, fileName: "Source.mov", duration: Time(seconds: 20),
                                  width: 640, height: 360, frameRate: rate)
            base.media = [media]
            let initial = try base.insert(media: media.id, inTrack: base.videoTracks[0].id, at: rate.time(ofFrame: 18))
            let id = initial.id
            for speed in [0.1234, 0.33, 0.37, 0.666] {
                for reversed in [false, true] {
                    var p = base
                    try p.setSpeed(id, speed)
                    if reversed { try p.setReversed(id, true) }
                    try p.trimStart(id, to: initial.start + rate.time(ofFrame: 7))
                    try p.trimEnd(id, to: initial.start + rate.time(ofFrame: 211))
                    let clip = try XCTUnwrap(p.clip(id))
                    let center = clip.start + rate.time(ofFrame: 33)
                    let channel = KeyframedProperty.clip(.opacity)
                    try p.setKeyframe(.opacity, of: id, at: center, value: 0.4)
                    try p.setKeyframe(.opacity, of: id, at: clip.end, value: 0.8)
                    let graph = try p.graphSamples(property: channel, clip: id, range: clip.range, count: 10)
                    let keys = KeyframeGraphWindow.visible(graph, clip: clip, rate: rate)
                    XCTAssertEqual(keys.map(\.time), [center, clip.end])
                    for key in keys { XCTAssertEqual(key.sourceTime, clip.sourceTime(at: key.time)) }
                    let zoom = KeyframeGraphWindow.focus(center, duration: .zero, in: clip.range, rate: rate)
                    let axes = GraphAxes(size: CGSize(width: 320, height: 140), range: zoom, bounds: 0...1)
                    XCTAssertEqual(axes.time(-300), zoom.start)
                    XCTAssertEqual(axes.time(900), zoom.end)
                    let raw = try XCTUnwrap(p.moveKeyframes(channel, of: id, at: [center], by: rate.frame).first)
                    let moved = KeyframeGraphWindow.position(raw, clip: clip, rate: rate)
                    let next = KeyframeGraphWindow.following(moved, in: zoom)
                    XCTAssertEqual(next.duration, zoom.duration)
                    XCTAssertTrue((next.start...next.end).contains(moved))
                    XCTAssertLessThanOrEqual(abs((next.start - zoom.start).flicks), 10)
                    let after = try p.graphSamples(property: channel, clip: id, range: next, count: 10)
                    XCTAssertEqual(KeyframeGraphWindow.visible(after, clip: clip, rate: rate).first?.time, moved)
                }
            }
        }
    }

    func testCurveResamplesOnlyOnChangedInputsIncludingUndoAndZoom() throws {
        var (p, id) = try project()
        let original = p
        let full = try XCTUnwrap(p.clip(id)).range
        let cache = KeyframeGraphCache()
        var requests = 0
        func display(_ project: Project, _ range: TimeRange, _ channel: KeyframedProperty) throws -> KeyframeGraph {
            let clip = try XCTUnwrap(project.clip(id))
            let graph = cache.read(clip: clip, range: range, rate: project.settings.frameRate, property: channel) {
                requests += 1
                return try? project.graphSamples(property: channel, clip: id, range: range, count: 200)
            }
            return try XCTUnwrap(graph)
        }
        let channel = KeyframedProperty.clip(.opacity)
        let empty = try display(p, full, channel)
        XCTAssertTrue(empty.keyframes.isEmpty)
        for _ in 0..<50 { XCTAssertEqual(try display(p, full, channel), empty) }
        XCTAssertEqual(requests, 1)
        try p.setKeyframe(.opacity, of: id, at: full.start, value: 0.7)
        let edited = try display(p, full, channel)
        XCTAssertEqual(edited.keyframes.first?.value, 0.7)
        XCTAssertEqual(try display(original, full, channel), empty)
        XCTAssertEqual(try display(p, full, channel), edited)
        XCTAssertEqual(requests, 4)
        let zoom = TimeRange(start: full.start, duration: Time(seconds: 1))
        XCTAssertEqual(try display(p, zoom, channel).samples.last?.time, zoom.end)
        XCTAssertTrue(try display(p, zoom, .clip(.volume)).keyframes.isEmpty)
        XCTAssertEqual(requests, 6)
    }

    func testFlatParameterHasUsableRangeAndOffscreenHandlesDoNotFlattenZoom() throws {
        var (p, id) = try project()
        let a = Time(seconds: 5), b = Time(seconds: 8)
        try p.setKeyframe(.volume, of: id, at: a, value: 0)
        let flat = try p.graphSamples(property: .clip(.volume), clip: id, range: try XCTUnwrap(p.clip(id)).range, count: 10)
        let full = try XCTUnwrap(p.clip(id)).range
        let bounds = KeyframeGraphWindow.bounds(flat, range: full, selection: a, property: .clip(.volume), limits: 0...4)
        XCTAssertEqual(bounds, 0...4)
        try p.setKeyframe(.volume, of: id, at: b, value: 1)
        try p.setKeyframeHandle(.clip(.volume), of: id, at: a, side: .outgoing, speed: 1000, influence: 0.5)
        let narrow = KeyframeGraphWindow.focus(b, duration: .zero, in: full, rate: p.settings.frameRate)
        let local = try p.graphSamples(property: .clip(.volume), clip: id, range: narrow, count: 100)
        XCTAssertGreaterThan(local.valueBounds.upperBound, 100)
        let zoom = KeyframeGraphWindow.bounds(local, range: narrow, selection: b, property: .clip(.volume), limits: 0...4)
        XCTAssertLessThanOrEqual(zoom.upperBound, 4)
    }

    func testSubframeWindowTapStaysVisibleAfterCorePasteSnapsAgain() throws {
        var (p, id) = try project()
        let clip = try XCTUnwrap(p.clip(id))
        let rate = p.settings.frameRate
        let center = clip.start + rate.time(ofFrame: 80)
        let board = KeyframeClipboard(keyframes: [Keyframe(time: .zero, value: 0.71)])
        for fraction in [0.08, 0.44, 0.61, 0.93] {
            let key = center + rate.frame.scaled(by: fraction)
            let range = KeyframeGraphWindow.focus(key, duration: .zero, in: clip.range, rate: rate)
            let axes = GraphAxes(size: CGSize(width: 220, height: 100), range: range, bounds: 0...1)
            for x: CGFloat in [-100, 24, 110, 196, 300] {
                let destination = KeyframeGraphWindow.frame(at: axes.time(x), in: range, rate: rate)
                let pasted = try p.pasteKeyframes(board, into: .clip(.opacity), of: id, at: destination)
                XCTAssertEqual(pasted, [destination])
                XCTAssertTrue((range.start...range.end).contains(destination))
            }
        }
    }

    func testTinyValueChangesRemainReadableAtFrameDetail() {
        let range = TimeRange(start: .zero, duration: FrameRate.ntsc60.time(ofFrame: 2))
        let axes = GraphAxes(size: CGSize(width: 220, height: 130), range: range, bounds: 0.9999991...0.9999992)
        XCTAssertNotEqual(axes.tick(axes.low), axes.tick(axes.high))
        XCTAssertNotEqual(GraphAxes.format(axes.low), GraphAxes.format(axes.low + axes.span / 100))
        XCTAssertNotEqual(axes.tick(axes.low), axes.tick(axes.low + axes.span / 100))
    }
}
