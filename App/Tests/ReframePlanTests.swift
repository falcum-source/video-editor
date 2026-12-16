import EditorCore
import XCTest
@testable import Editor

final class ReframePlanTests: XCTestCase {
    private func fixture() throws -> (Project, Clip) {
        var p = Project(name: "Reframe", settings: ProjectSettings(width: 1080, height: 1920, frameRate: .ntsc60))
        let item = MediaItem(name: "Host", kind: .video, fileName: "Host.mov", duration: Time(seconds: 5),
                             width: 1920, height: 1080)
        p.media = [item]
        let clip = try p.insert(media: item.id, inTrack: p.videoTracks[0].id, at: Time(seconds: 1))
        return (p, clip)
    }

    private func subject(_ clip: Clip, x: Double = 0.2, y: Double = 0) -> TrackedPath {
        let box = PictureBox(centerX: x, centerY: y, width: 0.1, height: 0.25)
        return TrackedPath([TrackSample(time: clip.sourceStart, box: box)])
    }

    func testTurnedSubjectAndAnimatedScaleStayCentredAtTheirSourceTimes() throws {
        for angle in [0.0, 90, 180, -90] {
            var (project, clip) = try fixture()
            try project.adjust(clip.id) { $0.transform.rotation = angle }
            try project.setKeyframe(.scale, of: clip.id, at: clip.start, value: 1, easing: .easeInOut)
            try project.setKeyframe(.scale, of: clip.id, at: clip.start + Time(seconds: 1), value: 2)
            clip = try XCTUnwrap(project.clip(clip.id))
            let plan = try ReframePlan(in: project, id: clip.id, found: subject(clip), smoothness: 50, zoom: nil)
            try plan.apply(to: &project)
            let changed = try XCTUnwrap(project.clip(clip.id))
            XCTAssertEqual(changed.keyframes.scale, clip.keyframes.scale)
            XCTAssertEqual(changed.transform.rotation, angle)
            for frame in 0...75 {
                let t = clip.start + project.settings.frameRate.time(ofFrame: Int64(frame))
                let p = project.framePoint(of: changed, pictureX: 0.2, pictureY: 0, at: t)
                XCTAssertEqual(p.x, 0, accuracy: 0.001)
                XCTAssertEqual(p.y, 0, accuracy: 0.001)
            }
            XCTAssertTrue(project.problems().isEmpty)
        }
    }

    func testReverseRampWithHoldsAndEasedTurnsFollowsTheRenderedPicture() throws {
        var (p, clip) = try fixture()
        try p.setSpeedRamp(clip.id, [SpeedKey(time: .zero, speed: 0.4),
                                     SpeedKey(time: Time(seconds: 2), speed: 2.5)])
        clip = try p.setReversed(clip.id, true)
        for easing in [Easing.hold, .easeIn, .easeOut, .easeInOut] {
            var project = p
            try project.setKeyframe(.rotation, of: clip.id, at: clip.start, value: -135)
            try project.setKeyframe(.rotation, of: clip.id, at: clip.end, value: 225, easing: easing)
            try project.setKeyframe(.scale, of: clip.id, at: clip.start, value: 2.5)
            try project.setKeyframe(.scale, of: clip.id, at: clip.end, value: 1.7, easing: easing)
            let before = try XCTUnwrap(project.clip(clip.id))
            let plan = try ReframePlan(in: project, id: clip.id, found: subject(clip, x: 0.08, y: 0.06),
                                       smoothness: 20, zoom: nil)
            try plan.apply(to: &project)
            let turned = try XCTUnwrap(project.clip(clip.id))
            XCTAssertEqual(turned.keyframes.rotation, before.keyframes.rotation)
            XCTAssertEqual(turned.keyframes.scale, before.keyframes.scale)
            XCTAssertEqual(turned.speedRamp, before.speedRamp)
            XCTAssertTrue(turned.reversed)
            let rate = p.settings.frameRate
            for frame in 0...rate.frameIndex(at: clip.duration) {
                let t = clip.start + rate.time(ofFrame: frame)
                let centre = project.framePoint(of: turned, pictureX: 0.08, pictureY: 0.06, at: t)
                XCTAssertEqual(centre.x, 0, accuracy: 0.001)
                XCTAssertEqual(centre.y, 0, accuracy: 0.001)
            }
            XCTAssertTrue(project.problems().isEmpty)
        }
    }

    func testStabilisedCropIsAppliedOnceAndRotationDoesNotRevealAnEdge() throws {
        var (project, clip) = try fixture()
        let analysis = MotionAnalysis(mediaID: clip.mediaID, sourceRange: clip.sourceRange, aspect: 16.0 / 9,
                                      times: [.zero], steps: [.identity])
        let solution = Stabilizer.solve(analysis, mode: .noMotion, smoothness: 50, maxZoom: 1.5)
        let steady = Stabilization(analysisID: analysis.id, clipID: clip.id, sourceRange: clip.sourceRange, crop: 1.2)
        try project.setStabilization(steady, of: clip.id)
        try project.adjust(clip.id) { $0.transform.rotation = 90 }
        clip = try XCTUnwrap(project.clip(clip.id))
        let first = try ReframePlan(in: project, id: clip.id, found: subject(clip, x: 0.1), smoothness: 50,
                                    zoom: 0.6, stabilization: solution)
        try first.apply(to: &project)
        let zoomed = try XCTUnwrap(project.clip(clip.id))
        XCTAssertEqual(zoomed.transform.scale, 2, accuracy: 0.001)
        let centre = project.framePoint(of: zoomed, pictureX: 0.12, pictureY: 0, at: clip.start)
        XCTAssertEqual(centre.x, 0, accuracy: 0.001)
        XCTAssertEqual(centre.y, 0, accuracy: 0.001)
        let edge = try ReframePlan(in: project, id: clip.id, found: subject(clip, x: 0.49, y: 0.49),
                                   smoothness: 50, zoom: nil, stabilization: solution)
        try edge.apply(to: &project)
        let shifted = try XCTUnwrap(project.clip(clip.id))
        // The nearest two edges are exactly flush with the output frame.
        let corner = project.framePoint(of: shifted, pictureX: 0.5, pictureY: 0.5, at: clip.start)
        XCTAssertEqual(corner.x, -0.5, accuracy: 0.001)
        XCTAssertEqual(corner.y, 0.5, accuracy: 0.001)
        XCTAssertThrowsError(try first.apply(to: &project))
    }

    func testNoDetectionOrLockCannotClearExistingMotion() throws {
        var (p, clip) = try fixture()
        try p.setKeyframe(.x, of: clip.id, at: clip.start, value: 0.1)
        clip = try XCTUnwrap(p.clip(clip.id))
        for path in [TrackedPath([]), TrackedPath([TrackSample(time: clip.sourceRange.end + Time(seconds: 1),
                                                                box: try XCTUnwrap(subject(clip).samples.first?.box))])] {
            XCTAssertThrowsError(try ReframePlan(in: p, id: clip.id, found: path, smoothness: 50, zoom: nil))
        }
        let plan = try ReframePlan(in: p, id: clip.id, found: subject(clip), smoothness: 50, zoom: nil)
        let location = try XCTUnwrap(p.locate(clip.id))
        p.tracks[location.track].locked = true
        XCTAssertThrowsError(try plan.apply(to: &p))
        XCTAssertEqual(p.clip(clip.id), clip)
    }
}
