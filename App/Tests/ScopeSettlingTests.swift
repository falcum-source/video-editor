import XCTest
@testable import Editor

final class ScopeSettlingTests: XCTestCase {
    func testFastScrubMeasuresOnlyTheLastPausedPosition() throws {
        var requests = ScopeSettling<Int>()
        for frame in 0..<600 { XCTAssertNil(requests.observe(frame)) }
        let ticket = try XCTUnwrap(requests.observe(599))
        XCTAssertNil(requests.observe(599))
        XCTAssertTrue(requests.finish(ticket, current: 599))
        for _ in 0..<600 { XCTAssertNil(requests.observe(599)) }
    }

    func testSeekWhileMeasuringDiscardsStaleResultAndBoundsWork() throws {
        var requests = ScopeSettling<Int>()
        XCTAssertNil(requests.observe(1))
        let first = try XCTUnwrap(requests.observe(1))
        XCTAssertNil(requests.observe(2))
        XCTAssertNil(requests.observe(2))
        XCTAssertFalse(requests.finish(first, current: 2))
        let second = try XCTUnwrap(requests.observe(2))
        XCTAssertFalse(requests.finish(second, current: nil)) // playback started
        XCTAssertNil(requests.observe(nil))
        XCTAssertNil(requests.observe(3))
        let last = try XCTUnwrap(requests.observe(3))
        XCTAssertTrue(requests.finish(last, current: 3))
    }

    func testNewCompositionOrScopeAtSamePositionCannotUseOldResult() throws {
        var requests = ScopeSettling<Int>()
        XCTAssertNil(requests.observe(0))
        let old = try XCTUnwrap(requests.observe(0))
        requests.invalidate()
        XCTAssertNil(requests.observe(0))
        XCTAssertFalse(requests.finish(old, current: 0))
        let changed = try XCTUnwrap(requests.observe(0))
        XCTAssertTrue(requests.finish(changed, current: 0))
        XCTAssertTrue(requests.settled)
        requests.invalidate()
        XCTAssertFalse(requests.settled)
    }
}
