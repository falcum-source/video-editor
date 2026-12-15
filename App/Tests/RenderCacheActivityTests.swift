import XCTest
@testable import Editor

final class RenderCacheActivityTests: XCTestCase {
    func testLongPlaybackStartsANewIdlePeriodForAutomaticWork() {
        var activity = RenderCacheActivity(now: 0)
        activity.interacted(at: 5)
        activity.interacted(at: 65)
        XCTAssertFalse(activity.canRender(at: 65, requested: false, automatic: true))
        XCTAssertFalse(activity.canRender(at: 67.99, requested: false, automatic: true))
        XCTAssertTrue(activity.canRender(at: 68, requested: false, automatic: true))
        XCTAssertFalse(activity.canRender(at: 68, requested: false, automatic: false))
        XCTAssertTrue(activity.canRender(at: 65, requested: true, automatic: false))
    }

    func testRepeatedReplayDoesNotRequestPlayerReloads() {
        var activity = RenderCacheActivity(now: 0)
        var updates = 0
        for run in 0..<100 {
            let start = Double(run) * 10
            activity.interacted(at: start)
            activity.filesChanged(at: start + 1)
            if activity.takeUpdate(at: start + 8, busy: true) { updates += 1 }
            activity.interacted(at: start + 9.5)
            if activity.takeUpdate(at: start + 9.5, busy: false) { updates += 1 }
            if activity.takeUpdate(at: start + 9.99, busy: false) { updates += 1 }
        }
        XCTAssertEqual(updates, 0)
        XCTAssertTrue(activity.takeUpdate(at: 1000.25, busy: false))
        XCTAssertFalse(activity.takeUpdate(at: 1001, busy: false))
    }

    func testScrubAndEditRefreshSupersedePendingFiles() {
        var activity = RenderCacheActivity(now: 0)
        activity.filesChanged(at: 2)
        for i in 0..<120 {
            let t = 2 + Double(i) / 60
            activity.interacted(at: t)
            XCTAssertFalse(activity.takeUpdate(at: t, busy: false))
        }
        XCTAssertFalse(activity.canRender(at: 6, requested: false, automatic: true))
        activity.filesApplied()
        XCTAssertFalse(activity.takeUpdate(at: 8, busy: false))
    }

    func testBurstsAreCoalescedWithoutStarvingContinuousCacheOpens() {
        var activity = RenderCacheActivity(now: 0)
        activity.filesChanged(at: 2)
        activity.filesChanged(at: 2.125)
        XCTAssertFalse(activity.takeUpdate(at: 2.25, busy: false))
        XCTAssertTrue(activity.takeUpdate(at: 2.375, busy: false))
        for tick in 0..<12 {
            let t = 4 + Double(tick) / 8
            activity.filesChanged(at: t)
            XCTAssertFalse(activity.takeUpdate(at: t, busy: false))
        }
        activity.filesChanged(at: 5.5)
        XCTAssertTrue(activity.takeUpdate(at: 5.5, busy: false))
        XCTAssertFalse(activity.takeUpdate(at: 6, busy: false))
    }
}
