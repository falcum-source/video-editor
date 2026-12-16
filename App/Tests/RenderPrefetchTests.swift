import EditorCore
import XCTest
@testable import Editor

final class RenderPrefetchTests: XCTestCase {
    private func plan(_ hashes: [String]) -> [RenderUnit] {
        hashes.enumerated().map { i, hash in
            RenderUnit(range: TimeRange(start: Time(seconds: Double(i)), duration: Time(seconds: 1)),
                       hash: hash, cost: 1)
        }
    }

    func testReadAheadWrapsAtEndAndUsesFirstWantedInstance() {
        let units = plan(["a", "b", "c", "a", "d", "c"])
        let wanted: Set<String> = ["a", "c", "d"]
        var queue = RenderPrefetch(units, playhead: Time(seconds: 2), wanted: wanted)
        XCTAssertNil(queue.next(opening: 4))
        XCTAssertEqual(queue.next(opening: 3), "c")
        XCTAssertEqual(queue.next(opening: 3), "a")
        XCTAssertEqual(queue.next(opening: 3), "d")
        XCTAssertNil(queue.next(opening: 0))
        queue = RenderPrefetch(units, playhead: Time(seconds: 6), wanted: wanted)
        XCTAssertEqual(queue.next(opening: 0), "a")
        queue.resume(units, at: Time(seconds: 4.5))
        XCTAssertEqual(queue.next(opening: 1), "d")
        XCTAssertEqual(queue.next(opening: 2), "c")
        XCTAssertTrue(queue.isEmpty)
    }

    func testOpeningALargeProjectDuringReplayPausesAfterFourAndResumes() {
        let hashes = (0..<1800).map { String($0) }
        let units = plan(hashes)
        var queue = RenderPrefetch(units, playhead: .zero, wanted: Set(hashes))
        var activity = RenderCacheActivity(now: 0)
        var opened = Set<String>()
        while let next = queue.next(opening: opened.count) { opened.insert(next) }
        XCTAssertEqual(opened.count, 4)
        for event in 0..<7200 {
            let now = 1 + Double(event) / 120
            let playing = event < 3600
            if !playing { activity.interacted(at: now) }
            if activity.canPrefetch(at: now, busy: playing), let next = queue.next(opening: 0) {
                opened.insert(next)
            }
        }
        XCTAssertEqual(opened.count, 4)
        XCTAssertFalse(activity.canPrefetch(at: 61.2, busy: false))
        XCTAssertTrue(activity.canPrefetch(at: 61.25, busy: false))
        queue.resume(units, at: Time(seconds: 768))
        XCTAssertEqual(queue.next(opening: 0), "768")
        opened.insert("768")
        while let next = queue.next(opening: 0) { XCTAssertTrue(opened.insert(next).inserted) }
        XCTAssertEqual(opened, Set(hashes))
    }
}
