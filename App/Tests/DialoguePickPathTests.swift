import EditorCore
import Foundation
import XCTest
@testable import Editor

final class DialoguePickPathTests: XCTestCase {
    typealias Path = DialoguePickPath
    let face = PictureBox(centerX: -0.10, centerY: 0.08, width: 0.16, height: 0.25)

    func testBothDirectionsStopOnLossJumpOrOcclusion() {
        let anchor = TrackSample(time: Time(seconds: 2), box: face)
        XCTAssertTrue(Path.accepts(anchor, after: nil))
        for sign in [-1.0, 1.0] {
            var next = TrackSample(time: Time(seconds: 2 + sign / 30), box: face)
            next.box.centerX += 0.02
            XCTAssertTrue(Path.accepts(next, after: anchor))
            next.confidence = 0.49
            XCTAssertFalse(Path.accepts(next, after: anchor))
            next.confidence = 1
            next.box.centerX += 0.12
            XCTAssertFalse(Path.accepts(next, after: anchor))
            next.box = face.grown(by: 2.5)
            XCTAssertFalse(Path.accepts(next, after: anchor))
            next.box = face
            next.time = Time(seconds: 2 + sign * 0.26)
            XCTAssertFalse(Path.accepts(next, after: anchor))
        }
        var bad = face
        bad.centerX = 0.48
        XCTAssertFalse(Path.inside(bad))
        bad.centerX = .nan
        XCTAssertFalse(Path.inside(bad))
    }

    func testReversedTrimmedRampDoesNotFollowAnotherUseOfSameMedia() {
        var clip = Clip(mediaID: UUID(), start: Time(seconds: 3), duration: Time(seconds: 2))
        clip.sourceStart = Time(seconds: 12)
        clip.reversed = true
        clip.speedRamp = [SpeedKey(time: .zero, speed: 0.5, easing: .linear), SpeedKey(time: clip.duration, speed: 1.5)]
        let other = Clip(mediaID: clip.mediaID, start: clip.start, duration: clip.duration)
        let middle = Time(seconds: 4)
        let probes = [DialogueTracking.Probe(caption: 0, time: clip.start, target: clip),
                      .init(caption: 0, time: middle, target: clip),
                      .init(caption: 0, time: middle, target: nil),
                      .init(caption: 1, time: middle, target: other),
                      .init(caption: 1, time: clip.end, target: clip)]
        let times = Path.times(probes, clip: clip)
        XCTAssertEqual(times, [Time(seconds: 14), Time(seconds: 13.25), nil, nil, nil])
        XCTAssertEqual(Path.range(times, anchor: Time(seconds: 13), in: clip.sourceRange),
                       TimeRange(start: Time(seconds: 13), end: Time(seconds: 14)))
        XCTAssertNil(Path.range([nil], anchor: middle, in: clip.sourceRange))
    }

    func testInterpolatesWithoutHoldingLostPositions() throws {
        var right = face
        right.centerX += 0.04
        let path = TrackedPath([TrackSample(time: Time(seconds: 2), box: face),
                                TrackSample(time: Time(seconds: 2.1), box: right)])
        let boxes = Path.boxes(path, at: [Time(seconds: 1.99), Time(seconds: 2.05), nil, Time(seconds: 2.11)])
        XCTAssertNil(boxes[0])
        XCTAssertEqual(try XCTUnwrap(boxes[1]).centerX, -0.08, accuracy: 1e-8)
        XCTAssertNil(boxes[2])
        XCTAssertNil(boxes[3])
    }
}
