import EditorCore
import XCTest
@testable import Editor

final class PreviewSeekQueueTests: XCTestCase {
    func testReplayBeforeRewindLandsDropsLastFrameAndReusesRewind() {
        var queue = PreviewSeekQueue()
        XCTAssertTrue(queue.begin(.zero))
        for _ in 0..<100 {
            XCTAssertFalse(queue.begin(Time(seconds: 9) - FrameRate.fps30.frame))
            XCTAssertNotNil(queue.pending)
            XCTAssertEqual(queue.exactTarget, .zero)
            XCTAssertFalse(queue.begin(.zero))
            XCTAssertNil(queue.pending)
        }
        XCTAssertNil(queue.complete())
        XCTAssertFalse(queue.inFlight)
        XCTAssertTrue(queue.begin(.zero), "After landing, a new jump is independent")
    }

    func testFastScrubKeepsNewestFrameAndStillLandsExactly() throws {
        var queue = PreviewSeekQueue()
        XCTAssertTrue(queue.begin(.zero))
        for frame in 1...120 {
            XCTAssertFalse(queue.begin(Time(flicks: Int64(frame) * FrameRate.fps30.frame.flicks), scrubbing: true))
        }
        let latest = try XCTUnwrap(queue.complete())
        XCTAssertTrue(latest.scrubbing)
        XCTAssertEqual(latest.target, Time(seconds: 4))
        XCTAssertTrue(queue.begin(latest.target, near: true))
        XCTAssertFalse(queue.begin(latest.target))
        let exact = try XCTUnwrap(queue.complete())
        XCTAssertFalse(exact.scrubbing)
        XCTAssertEqual(exact.target, latest.target)
    }

    func testPlayInterruptsEvenTheLastApproximateScrubAndKeepsTheNewestJump() {
        let target = Time(seconds: 10)
        var queue = PreviewSeekQueue()
        XCTAssertNil(queue.playbackRetarget)
        XCTAssertTrue(queue.begin(target, near: true))
        XCTAssertNil(queue.pending)
        XCTAssertEqual(queue.playbackRetarget, target)
        for n in 1...120 {
            let at = target + Time(flicks: Int64(n) * FrameRate.fps30.frame.flicks)
            XCTAssertFalse(queue.begin(at, scrubbing: true))
            XCTAssertEqual(queue.playbackRetarget, at)
        }
        XCTAssertFalse(queue.begin(.zero))
        XCTAssertEqual(queue.playbackRetarget, .zero)
        _ = queue.complete()
        XCTAssertNil(queue.playbackRetarget)
        XCTAssertTrue(queue.begin(target))
        XCTAssertNil(queue.playbackRetarget, "Exact seeks need no restart")
        XCTAssertFalse(queue.begin(.zero))
        XCTAssertEqual(queue.playbackRetarget, .zero)
        XCTAssertFalse(queue.begin(target))
        XCTAssertNil(queue.playbackRetarget)
    }

    func testResizeOrEditNeedsOneFreshPictureEvenAtSamePosition() {
        var queue = PreviewSeekQueue()
        let frame = FrameRate.ntsc30.frame
        XCTAssertTrue(queue.begin(frame))
        queue.invalidatePicture()
        XCTAssertFalse(queue.begin(frame))
        XCTAssertFalse(queue.begin(frame))
        XCTAssertEqual(queue.complete()?.target, frame)
        XCTAssertTrue(queue.begin(frame))
        XCTAssertFalse(queue.begin(frame))
        XCTAssertNil(queue.complete())
    }

    func testQualityChangesDuringRewindKeepOnlyNewestExactPicture() throws {
        var queue = PreviewSeekQueue()
        XCTAssertFalse(queue.redrawIfBusy(at: .zero))
        XCTAssertFalse(queue.inFlight)
        XCTAssertTrue(queue.begin(.zero))
        for _ in 0..<60 { XCTAssertTrue(queue.redrawIfBusy(at: .zero)) }
        XCTAssertNil(queue.exactTarget)
        XCTAssertEqual(queue.playbackRetarget, .zero)
        let last = Time(seconds: 56.67) - FrameRate.ntsc60.frame
        XCTAssertFalse(queue.begin(last, scrubbing: true))
        XCTAssertTrue(queue.redrawIfBusy(at: last))
        let next = try XCTUnwrap(queue.complete())
        XCTAssertFalse(next.scrubbing)
        XCTAssertEqual(next.target, last)
        XCTAssertTrue(queue.begin(last))
        XCTAssertNil(queue.complete())
    }
}
