import EditorCore
import XCTest
@testable import Editor

final class TrackingWindowTests: XCTestCase {
    func testUprightTrackerStartsOnPreviewFrameAndVisitsEachNeighbourOnce() throws {
        let step = FrameRate.fps30.frame
        let clip = Clip(mediaID: UUID(), start: Time(seconds: 4), duration: Time(seconds: 2),
                        sourceStart: Time(seconds: 3))
        let cursor = clip.start + step.scaled(by: 10.6)
        let selected = try XCTUnwrap(TrackingWindow(clip: clip, at: cursor))
        let anchor = clip.sourceStart + step.scaled(by: 10)
        XCTAssertEqual(selected.source, clip.sourceTime(at: cursor))
        XCTAssertEqual(selected.picture, selected.source)
        XCTAssertEqual(selected.sweep(from: anchor, backwards: true).end, anchor)
        XCTAssertEqual(selected.sweep(from: anchor, backwards: false).start, selected.source)
        for backwards in [true, false] {
            XCTAssertNil(selected.sampleTime(anchor, duration: step, anchor: anchor, backwards: backwards))
            let next = backwards ? anchor - step : anchor + step
            XCTAssertEqual(selected.sampleTime(next, duration: step, anchor: anchor, backwards: backwards), next)
            XCTAssertNil(selected.sampleTime(next, duration: step, anchor: anchor, backwards: !backwards))
        }
    }

    func testReverseMatchesExclusiveEndOfEachVariableFrameAndTrim() throws {
        var clip = Clip(mediaID: UUID(), start: Time(seconds: 2), duration: Time(seconds: 3),
                        sourceStart: Time(seconds: 7))
        clip.reversed = true
        let tick = Time(flicks: 1)
        let first = try XCTUnwrap(TrackingWindow(clip: clip, at: clip.start))
        XCTAssertEqual(first.picture, clip.sourceRange.end - tick)
        XCTAssertTrue(first.sweep(from: first.picture, backwards: false).isEmpty)
        let cursor = clip.start + Time(seconds: 1)
        let window = try XCTUnwrap(TrackingWindow(clip: clip, at: cursor))
        let at = Time(seconds: 9)
        XCTAssertEqual(window.picture, at - tick)
        XCTAssertEqual(window.source, at)
        let anchor = at - Time(seconds: 0.041)
        let preceding = anchor - Time(seconds: 0.024)
        let following = Time(seconds: 0.028)
        XCTAssertEqual(window.sampleTime(preceding, duration: anchor - preceding, anchor: anchor, backwards: true), anchor)
        XCTAssertEqual(window.sampleTime(at, duration: following, anchor: anchor, backwards: false), at + following)
        XCTAssertNil(window.sampleTime(clip.sourceRange.end, duration: following, anchor: anchor, backwards: false))
        XCTAssertNil(window.sampleTime(clip.sourceStart - tick, duration: following, anchor: anchor, backwards: true))
    }

    func testFaceRedactionsSkipOnlyCompletelyInactiveCoverage() {
        let at = Time(seconds: 1)
        var mask = Mask(shape: .ellipse)
        mask.opacity = Animatable(value: 0)
        for mode in [MaskMode.pixelate, .blur] {
            mask.mode = mode
            mask.inverted = false
            mask.opacity.keyframes = [Keyframe(time: .zero, value: 0, easing: .hold),
                                      Keyframe(time: at, value: 0.0001, easing: .hold)]
            XCTAssertFalse(mask.needsRedaction(at: at - Time(flicks: 1)))
            XCTAssertTrue(mask.needsRedaction(at: at))
            mask.inverted = true
            XCTAssertTrue(mask.needsRedaction(at: .zero))
        }
        mask.mode = .cut
        XCTAssertFalse(mask.needsRedaction(at: at))
    }

    func testManyFaceMasksOnlyBuildVisiblePasses() throws {
        var project = Project(name: "Crowd")
        let item = MediaItem(name: "Clip", kind: .video, fileName: "Clip.mov", duration: Time(seconds: 120),
                             width: 1080, height: 1920, frameRate: .fps30, hasAudio: true)
        project.media = [item]
        let clip = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        let box = PictureBox(centerX: 0, centerY: 0, width: 0.2, height: 0.15)
        let paths = (0..<100).map { i in
            TrackedPath([TrackSample(time: Time(seconds: Double(i)), box: box),
                         TrackSample(time: Time(seconds: Double(i) + 0.25), box: box)])
        }
        let audio = project.audioTracks
        _ = try project.addRedactionMasks(for: paths, to: clip.id)
        let masks = try XCTUnwrap(project.clip(clip.id)).masks
        XCTAssertEqual(masks.count, 100)
        XCTAssertEqual(masks.filter { $0.needsRedaction(at: Time(seconds: 34.125)) }.count, 1)
        XCTAssertEqual(masks.filter { $0.needsRedaction(at: Time(seconds: 107)) }.count, 0)
        XCTAssertEqual(project.audioTracks, audio)
    }
}
