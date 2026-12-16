import Foundation
import XCTest
@testable import Editor

final class ArchiveFileAccessTests: XCTestCase {
    func testCancelInterruptsAProviderWaitBeforeAnyAccessorRuns() async {
        let waiting = expectation(description: "Provider is waiting")
        let cancelled = expectation(description: "Coordinator cancelled")
        cancelled.assertForOverFulfill = true
        let signal = DispatchSemaphore(value: 0)
        let work = Task.detached {
            try await ArchiveFileAccess.wait(request: { _ in
                waiting.fulfill()
                XCTAssertEqual(signal.wait(timeout: .now() + 5), .success)
                return CocoaError(.userCancelled)
            }, cancel: {
                cancelled.fulfill()
                signal.signal()
            }, use: { _ in XCTFail("Cancelled before a file was available") })
        }
        await fulfillment(of: [waiting], timeout: 3)
        work.cancel()
        work.cancel()
        do {
            try await work.value
            XCTFail("Unexpected access after cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("The inbox expects cancellation, got \(error)")
        }
        await fulfillment(of: [cancelled], timeout: 1)
    }

    func testLateGrantCannotExtractACancelledFile() async throws {
        let url = URL(fileURLWithPath: "/tmp/unused.destinova")
        do {
            try await Task.detached {
                try await ArchiveFileAccess.wait(request: { grant in
                    withUnsafeCurrentTask { $0?.cancel() }
                    grant(url)
                    return nil
                }, cancel: {}, use: { _ in XCTFail("Extraction must not start") })
            }.value
            XCTFail("A late provider grant must not revive an import")
        } catch is CancellationError {}
    }

    func testCancelAfterPublicationDoesNotLoseTheReceipt() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Ready.destinova")
        let saved = try await Task.detached {
            try await ArchiveFileAccess.wait(request: { grant in
                grant(url)
                withUnsafeCurrentTask { $0?.cancel() }
                return CocoaError(.userCancelled)
            }, cancel: {}, use: { target in
                try Data([42]).write(to: target, options: .withoutOverwriting)
                return target
            })
        }.value
        XCTAssertEqual(saved, url)
        XCTAssertEqual(try Data(contentsOf: saved), Data([42]))
    }
}
