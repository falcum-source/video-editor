import XCTest
@testable import Editor

final class ThumbnailQueueTests: XCTestCase {
    private typealias Queue = ThumbnailQueue<Int, Int>

    func testRecyclingDoesNotCancelAnotherConsumerOrAnAwaitedCover() throws {
        let queue = Queue()
        var frames: [Int] = []
        let first = queue.add(1) { _ in XCTFail("Recycled tile") }
        queue.add(1) { frames.append($0 ?? -1) }
        queue.cancel(first)
        let decode = try XCTUnwrap(queue.start())
        let second = queue.add(1, interactive: true) { _ in XCTFail("Dismissed trim") }
        queue.cancel(second)
        XCTAssertNil(queue.start())
        queue.add(1) { frames.append(($0 ?? -1) + 1) }
        let callbacks = try XCTUnwrap(queue.finish(decode))
        callbacks.forEach { $0(7) }
        XCTAssertEqual(frames.sorted(), [7, 8])
        XCTAssertNil(queue.finish(decode))
        XCTAssertTrue(queue.active.isEmpty)
    }

    func testTwoHourHotScrollRetainsOnlyCurrentTiles() throws {
        let queue = Queue()
        var window: [Queue.Ticket] = []
        var completed: [Int] = []
        for i in 0..<14_400 {
            if window.count == 12 { queue.cancel(window.removeFirst()) }
            window.append(queue.add(i) { _ in completed.append(i) })
            XCTAssertLessThanOrEqual(queue.pending, 12)
        }
        while let decode = queue.start() {
            try XCTUnwrap(queue.finish(decode)).forEach { $0(1) }
        }
        XCTAssertEqual(completed, Array(14_388..<14_400))
    }

    func testTrimPromotesPendingFrameWithoutStarvingOrdinaryTiles() throws {
        let queue = Queue()
        for i in 0..<8 { queue.add(i) { _ in } }
        let one = try XCTUnwrap(queue.start())
        let two = try XCTUnwrap(queue.start())
        XCTAssertNil(queue.start())
        XCTAssertEqual(queue.active, [0, 1])
        for i in 5..<8 { queue.add(i, interactive: true) { _ in } }
        queue.add(8, interactive: true) { _ in }
        XCTAssertEqual(queue.pending, 7)
        _ = queue.finish(two)
        for expected in [5, 6, 7, 2, 8, 3, 4] {
            let job = try XCTUnwrap(queue.start())
            XCTAssertEqual(job.key, expected)
            XCTAssertNil(queue.start())
            _ = queue.finish(job)
        }
        _ = queue.finish(one)
        XCTAssertTrue(queue.active.isEmpty)
        XCTAssertFalse(queue.canStart)
    }

    func testProjectSwitchDrainsContinuationsAndIgnoresOldCompletion() throws {
        let queue = Queue(limit: 1)
        var covers = 0
        let stale = queue.add(11) { frame in XCTAssertNil(frame); covers += 1 }
        queue.add(12) { frame in XCTAssertNil(frame); covers += 1 }
        let old = try XCTUnwrap(queue.start())
        let released = queue.removeAll()
        var new: Int?
        queue.add(11) { new = $0 }
        let fresh = try XCTUnwrap(queue.start())
        released.forEach { $0(nil) }
        XCTAssertEqual(covers, 2)
        queue.cancel(stale)
        XCTAssertNil(queue.finish(old))
        XCTAssertEqual(queue.active, [11])
        try XCTUnwrap(queue.finish(fresh)).forEach { $0(42) }
        XCTAssertEqual(new, 42)
        XCTAssertTrue(queue.removeAll().isEmpty)
    }

    func testLeavingAndReturningDuringDecodeReusesWork() throws {
        let queue = Queue(limit: 1)
        let token = queue.add(1) { _ in XCTFail("Cancelled") }
        let job = try XCTUnwrap(queue.start())
        queue.cancel(token)
        queue.add(2) { _ in }
        XCTAssertNil(queue.start())
        var picture: Int?
        queue.add(1) { picture = $0 }
        queue.cancel(token)
        try XCTUnwrap(queue.finish(job)).forEach { $0(9) }
        XCTAssertEqual(picture, 9)
        XCTAssertEqual(queue.start()?.key, 2)
    }

    func testCancellationInTheMiddleCannotBreakEitherLane() throws {
        let queue = Queue()
        let tickets = (0..<20).map { queue.add($0, interactive: $0 % 2 == 0) { _ in } }
        for index in [9, 6, 8, 4, 17, 1, 0, 19, 18] { queue.cancel(tickets[index]) }
        var result: [Int] = []
        while let job = queue.start() {
            result.append(job.key)
            _ = queue.finish(job)
        }
        XCTAssertEqual(result.filter { $0.isMultiple(of: 2) }, [2, 10, 12, 14, 16])
        XCTAssertEqual(result.filter { !$0.isMultiple(of: 2) }, [3, 5, 7, 11, 13, 15])
        XCTAssertEqual(queue.pending, 0)
    }
}
