import Foundation
import XCTest
@testable import Editor

final class CompositionRequestsTests: XCTestCase {
    func testSeekDropsAnAlreadySubmittedFrameAndDrainsOnlyTheOldWork() {
        let work = CompositionRequests()
        let waiting = DispatchSemaphore(value: 0)
        let stale = DispatchSemaphore(value: 0)
        let fresh = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        work.submit { old in
            work.finisher.async {
                waiting.signal()
                // Stand in for an in-flight GPU task. Submit the next seek from the
                // finisher once the previous request has been marked obsolete.
                let deadline = DispatchTime.now() + 2
                while work.isCurrent(old) && DispatchTime.now() < deadline {
                    Thread.sleep(forTimeInterval: 0.001)
                }
                if !work.isCurrent(old) { stale.signal() }
                work.submit { new in
                    work.finisher.async {
                        if work.isCurrent(new) { fresh.signal() }
                        XCTAssertEqual(release.wait(timeout: .now() + 2), .success)
                    }
                }
            }
        }
        XCTAssertEqual(waiting.wait(timeout: .now() + 2), .success)
        work.cancel()
        XCTAssertEqual(stale.wait(timeout: .now()), .success, "Cancel returned before the old frame drained")
        XCTAssertEqual(fresh.wait(timeout: .now() + 2), .success)
        release.signal()
        work.cancel()
    }

    func testBothQueuesCanReenterCancellationWithoutWaitingOnThemselves() {
        let work = CompositionRequests()
        let answered = DispatchSemaphore(value: 0)
        work.submit { first in
            work.cancel()
            XCTAssertFalse(work.isCurrent(first))
            work.submit { second in
                work.finisher.async {
                    XCTAssertTrue(work.isCurrent(second))
                    work.cancel()
                    XCTAssertFalse(work.isCurrent(second))
                    answered.signal()
                }
            }
        }
        XCTAssertEqual(answered.wait(timeout: .now() + 2), .success)
    }

    func testRepeatedEditsDoNotInvalidateAnotherCompositor() {
        let preview = CompositionRequests(), export = CompositionRequests()
        let done = DispatchSemaphore(value: 0)
        export.submit { generation in
            for _ in 0..<100 {
                preview.submit { ticket in
                    preview.finisher.async { _ = preview.isCurrent(ticket) }
                }
                preview.cancel()
            }
            XCTAssertTrue(export.isCurrent(generation))
            done.signal()
        }
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
    }
}
