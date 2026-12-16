import XCTest
@testable import Editor

final class PlayheadAnnouncementsTests: XCTestCase {
    func testDelayedCallbackDoesNotConsumeNextSlot() {
        var notices = PlayheadAnnouncements(interval: 1)
        XCTAssertEqual(notices.changed(at: 0, playing: true), .send)
        XCTAssertEqual(notices.changed(at: 0.1, playing: true), .schedule(1))
        XCTAssertEqual(notices.changed(at: 0.2, playing: true), .pending)
        XCTAssertEqual(notices.changed(at: 1.1, playing: true), .send)
        XCTAssertEqual(notices.changed(at: 1.2, playing: true), .schedule(2.1))
        XCTAssertFalse(notices.fire(1, at: 1.3))
        XCTAssertTrue(notices.fire(2.1, at: 2.2))
        XCTAssertFalse(notices.fire(2.1, at: 2.3))
    }

    func testPauseAndScrubRetirePlaybackCallbackAndSendEverySeek() {
        var notices = PlayheadAnnouncements(interval: 1)
        XCTAssertEqual(notices.changed(at: 0, playing: true), .send)
        XCTAssertEqual(notices.changed(at: 0.1, playing: true), .schedule(1))
        notices.cancel()
        XCTAssertFalse(notices.fire(1, at: 1))
        for index in 101...149 {
            XCTAssertEqual(notices.changed(at: Double(index) / 100, playing: false), .send)
        }
        guard case .schedule(let due) = notices.changed(at: 1.5, playing: true) else { return XCTFail() }
        XCTAssertTrue(notices.fire(due, at: 2.5))
    }

    func testBusyMainQueueStaysWithinBudgetAndFinalTickIsPublished() {
        for rate in [30, 60, 120] {
            for delay in [0.0, 0.005, 0.012, 0.03] {
                var notices = PlayheadAnnouncements(interval: 1 / 15)
                var callbacks = [Double]()
                var sent = 0, last = -1, current = 0
                func drain(at now: Double) {
                    while let due = callbacks.first, due + delay <= now {
                        callbacks.removeFirst()
                        if notices.fire(due, at: due + delay) {
                            sent += 1
                            last = current
                        }
                    }
                }
                for tick in 0..<(60 * rate) {
                    let now = Double(tick) / Double(rate)
                    drain(at: now)
                    current = tick
                    switch notices.changed(at: now, playing: true) {
                    case .send: sent += 1; last = tick
                    case .schedule(let due): callbacks.append(due)
                    case .pending: break
                    }
                }
                drain(at: 61)
                XCTAssertEqual(last, current)
                XCTAssertLessThanOrEqual(sent, 901)
                XCTAssertGreaterThan(sent, 500)
            }
        }
    }
}
