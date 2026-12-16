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
}
