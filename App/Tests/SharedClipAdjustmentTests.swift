import EditorCore
import XCTest
@testable import Editor

final class SharedClipAdjustmentTests: XCTestCase {
    private let rate = FrameRate.ntsc30
    private func frame(_ n: Int64) -> Time { rate.time(ofFrame: n) }

    private func fixture() throws -> (Project, UUID, UUID) {
        var project = Project(name: "Shared motion", settings: ProjectSettings(frameRate: rate))
        let item = MediaItem(name: "Screen recording", kind: .video, fileName: "screen.mov",
                             duration: frame(600), frameRate: rate, hasAudio: true)
        project.media = [item]
        let a = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        let layer = project.addTrack(.video)
        let b = try project.insert(media: item.id, inTrack: layer, at: frame(20))
        try project.trimStart(b.id, to: frame(30))
        return (project, a.id, b.id)
    }

    private func group(_ p: Project, _ a: UUID, _ b: UUID) throws -> EffectSelection {
        try XCTUnwrap(EffectSelection(project: p, path: [], primary: a, chosen: [a, b]))
    }

    func testPlainAndReversedMotionAcrossOneDragHaveOneUndo() throws {
        var (p, a, b) = try fixture()
        let at = try XCTUnwrap(p.locate(b))
        p.tracks[at.track].clips[at.clip].reversed = true
        let early = frame(40), now = frame(100)
        try p.setKeyframe(.scale, of: b, at: early, value: 2, easing: .hold)
        let selected = try group(p, a, b)
        let property = SharedClipAdjustment.motion(.scale)
        XCTAssertTrue(property.read(selected, rate: rate, at: now).mixed)
        var history = History(p)
        history.beginDrag()
        for n in 1...20 {
            try history.perform("Scale") {
                try property.apply(Double(n) / 10, to: selected, in: &$0, at: now, dragging: true)
            }
        }
        history.endDrag("Scale")
        let changed = try group(history.project, a, b)
        XCTAssertFalse(property.read(changed, rate: rate, at: now).mixed)
        XCTAssertEqual(changed.clips[0].transform.scale, 2)
        XCTAssertTrue(changed.clips[0].keyframes.scale.isEmpty)
        let reversed = changed.clips[1]
        XCTAssertEqual(reversed.keyframes.scale.map(\.time), [reversed.sourceTime(at: now), reversed.sourceTime(at: early)])
        XCTAssertEqual(reversed.keyframes.scale.last?.easing, .hold)
        XCTAssertEqual(history.project.audioTracks, p.audioTracks)
        XCTAssertTrue(history.undo())
        XCTAssertEqual(history.project, p)
        XCTAssertFalse(history.undo())
    }

    func testExistingKeysKeepEasingAndEditedTemporalHandles() throws {
        var (p, a, b) = try fixture()
        let now = frame(90)
        try p.setKeyframe(.rotation, of: a, at: now, value: 11, easing: .hold)
        for t in [frame(40), now, frame(200)] {
            try p.setKeyframe(.rotation, of: b, at: t, value: t == now ? 12 : 15)
        }
        try p.setKeyframeInterpolation(.bezier, .clip(.rotation), of: b, at: [now])
        let original = try XCTUnwrap(p.clip(b)).keyframes.rotation
        XCTAssertNotNil(original[1].temporal)
        let selected = try group(p, a, b)
        try SharedClipAdjustment.motion(.rotation).apply(20, to: selected, in: &p, at: now)
        XCTAssertEqual(p.clip(a)?.keyframes.rotation.first?.easing, .hold)
        let keys = try XCTUnwrap(p.clip(b)).keyframes.rotation
        XCTAssertEqual(keys[1].value, 20)
        XCTAssertEqual(keys.map(\.time), original.map(\.time))
        XCTAssertEqual(keys.map(\.temporal), original.map(\.temporal))
    }

    func testRetimedKeyUsesSnappedSourceAndOutsideBlocksAllMembers() throws {
        var (p, a, b) = try fixture()
        let at = try XCTUnwrap(p.locate(b))
        let length = try XCTUnwrap(p.clip(b)).duration
        p.tracks[at.track].clips[at.clip].speedRamp = [
            SpeedKey(time: .zero, speed: 0.4), SpeedKey(time: length, speed: 1.2)
        ]
        try p.setKeyframe(.opacity, of: b, at: frame(30), value: 0.4)
        let selected = try group(p, a, b)
        let original = p
        let property = SharedClipAdjustment.motion(.opacity)
        XCTAssertThrowsError(try property.apply(0.8, to: selected, in: &p, at: frame(10)))
        XCTAssertEqual(p, original)
        try property.apply(0.8, to: selected, in: &p, at: frame(120) + Time(flicks: 5))
        let changed = try XCTUnwrap(p.clip(b))
        XCTAssertEqual(changed.keyframes.opacity.last?.time, changed.sourceTime(at: frame(120)))
        XCTAssertEqual(changed.keyframes.opacity.last?.value, 0.8)
        XCTAssertEqual(p.clip(a)?.opacity, 0.8)
    }

    func testFadeUsesSharedFrameBudgetAndNeverConsumesAnotherFade() throws {
        var (p, a, b) = try fixture()
        let spare = frame(12)
        try p.adjust(a) { $0.fadeIn = frame(80) }
        try p.adjust(b) { $0.fadeOut = $0.duration - spare }
        let selected = try group(p, a, b)
        let row = SharedClipAdjustment.fadeIn
        XCTAssertEqual(row.limits(selected, rate: rate), 0...12)
        XCTAssertTrue(row.read(selected, rate: rate, at: .zero).mixed)
        let original = p
        XCTAssertThrowsError(try row.apply(13, to: selected, in: &p, at: .zero))
        XCTAssertEqual(p, original)
        var history = History(p)
        try history.perform("Fade") { try row.apply(12, to: selected, in: &$0, at: .zero) }
        let changed = try group(history.project, a, b)
        XCTAssertEqual(changed.clips.map(\.fadeIn), [spare, spare])
        XCTAssertEqual(changed.clips.map(\.fadeOut), selected.clips.map(\.fadeOut))
        XCTAssertEqual(history.project.audioTracks, p.audioTracks)
        XCTAssertTrue(history.undo())
        XCTAssertEqual(history.project, original)
        try p.adjust(b) { $0.fadeOut = $0.duration }
        let full = try group(p, a, b)
        XCTAssertEqual(row.limits(full, rate: rate), 0...0)
        try row.apply(0, to: full, in: &p, at: .zero)
        XCTAssertEqual(p.clip(a)?.fadeIn, .zero)
    }

    func testProtectionAndPathDataArePreserved() throws {
        var (p, a, b) = try fixture()
        let selected = try group(p, a, b)
        let at = try XCTUnwrap(p.locate(b))
        for locked in [false, true] {
            var changed = p
            changed.tracks[at.track].locked = locked
            changed.tracks[at.track].hidden = !locked
            let before = changed
            for row in SharedClipAdjustment.motionRows + SharedClipAdjustment.fadeRows {
                XCTAssertThrowsError(try row.apply(1, to: selected, in: &changed, at: frame(100), dragging: true))
            }
            XCTAssertEqual(changed, before)
        }
        try p.setKeyframe(.x, of: b, at: frame(50), value: -0.4)
        try p.setKeyframe(.x, of: b, at: frame(150), value: 0.4)
        try p.setMotionPath(true, of: b)
        let path = try group(p, a, b)
        let before = p
        XCTAssertThrowsError(try SharedClipAdjustment.motion(.x).apply(0.2, to: path, in: &p, at: frame(75)))
        XCTAssertEqual(p, before)
        try SharedClipAdjustment.motion(.opacity).apply(0.9, to: path, in: &p, at: frame(75))
        XCTAssertEqual(p.clip(b)?.keyframes, before.clip(b)?.keyframes)
    }
}
