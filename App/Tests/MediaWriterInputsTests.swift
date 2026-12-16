import Foundation
import XCTest
@testable import Editor

final class MediaWriterInputsTests: XCTestCase {
    private enum Failure: Error { case diskFull, interrupted, unexpectedTimeout }

    func testAppendFailureWakesWaiterWithoutAnotherReadyCallback() {
        let inputs = MediaWriterInputs(count: 3)
        let queue = DispatchQueue(label: "test.writer")
        queue.async {
            inputs.finish(0)
            inputs.fail(Failure.diskFull)
            // Another terminal callback must never replace the first failure.
            inputs.fail(Failure.interrupted)
            inputs.finish(1)
        }
        var polls = 0
        XCTAssertThrowsError(try inputs.wait(poll: .milliseconds(10)) {
            polls += 1
            return polls > 100 ? Failure.unexpectedTimeout : nil
        }) { XCTAssertEqual($0 as? Failure, .diskFull) }
        queue.sync {}
        for i in 0..<3 { XCTAssertFalse(inputs.isOpen(i)) }
    }

    func testCancellationOrWriterFailureWithoutAnyReadyCallbackStopsAllInputs() {
        for error in [Failure.interrupted, .diskFull] {
            let inputs = MediaWriterInputs(count: 2)
            var polls = 0
            XCTAssertThrowsError(try inputs.wait(poll: .milliseconds(1)) {
                polls += 1
                return polls >= 3 ? error : nil
            }) { XCTAssertEqual($0 as? Failure, error) }
            XCTAssertEqual(polls, 3)
            XCTAssertFalse(inputs.isOpen(0))
            XCTAssertFalse(inputs.isOpen(1))
        }
    }

    func testSlowHealthyInputSurvivesTimeoutsAndDuplicateEndSignals() throws {
        let inputs = MediaWriterInputs(count: 2)
        let queue = DispatchQueue(label: "test.writer")
        queue.sync {
            inputs.finish(0)
            inputs.finish(0)
        }
        var polls = 0
        try inputs.wait(poll: .milliseconds(1)) {
            polls += 1
            if polls == 10 { queue.async { inputs.finish(1) } }
            return polls > 1000 ? Failure.unexpectedTimeout : nil
        }
        XCTAssertGreaterThanOrEqual(polls, 10)
        XCTAssertFalse(inputs.isOpen(1))
    }

    func testCancellationAfterLastCallbackPreventsPublication() {
        let inputs = MediaWriterInputs(count: 1)
        inputs.finish(0)
        XCTAssertThrowsError(try inputs.wait { Failure.interrupted }) {
            XCTAssertEqual($0 as? Failure, .interrupted)
        }
    }
}
