import Foundation
import XCTest
@testable import Editor

final class PhotoRequestTests: XCTestCase {
    func testImmediateCallbackBeforeRequestID() async throws {
        let value = try await PhotoRequest<Int>.run { reply in
            reply(.success(12))
            return { XCTFail("Already finished") }
        }
        XCTAssertEqual(value, 12)
    }

    func testCancellationBeforeRegistrationDoesNotStartDownload() async {
        let job = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await PhotoRequest<Void>.run { _ in
                XCTFail("Should not start")
                return {}
            }
        }
        do { _ = try await job.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testCancellationWhileStartingStopsDownloadAndDiscardsLateFile() async {
        let stopped = expectation(description: "Underlying request stopped")
        let discarded = expectation(description: "Late file discarded")
        let job = Task {
            try await PhotoRequest<Int>.run(discard: { value in
                XCTAssertEqual(value, 7)
                discarded.fulfill()
            }) { reply in
                withUnsafeCurrentTask { $0?.cancel() }
                return {
                    stopped.fulfill()
                    reply(.success(7))
                }
            }
        }
        do { _ = try await job.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        await fulfillment(of: [stopped, discarded], timeout: 1)
    }

    func testCancellationDoesNotWaitForMissingPhotosCallback() async {
        let started = expectation(description: "Request started")
        let stopped = expectation(description: "Request stopped")
        let job = Task {
            try await PhotoRequest<Void>.run { _ in
                started.fulfill()
                return { stopped.fulfill() }
            }
        }
        await fulfillment(of: [started], timeout: 1)
        job.cancel()
        await fulfillment(of: [stopped], timeout: 1)
        do { _ = try await job.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testMovieChunksKeepOrderAndLateChunksAreIgnored() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let writer = try PhotoMovieWriter(url: file)
        for i in 0..<128 { writer.append(Data(repeating: UInt8(i), count: 65536)) }
        try writer.close()
        writer.append(Data([255]))
        try writer.close()
        let bytes = try Data(contentsOf: file)
        XCTAssertEqual(bytes.count, 8 * 1024 * 1024)
        for i in 0..<128 { XCTAssertEqual(bytes[i * 65536], UInt8(i)) }
    }

    func testUnavailableAndCancelledAreDistinct() {
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        let wrapped = NSError(domain: "Photos", code: 1, userInfo: [NSUnderlyingErrorKey: offline])
        XCTAssertTrue(PhotoImportIssue.needsDownload(wrapped))
        XCTAssertFalse(PhotoImportIssue.cancelled(wrapped))
        XCTAssertTrue(PhotoImportIssue.cancelled(CocoaError(.userCancelled)))
        XCTAssertTrue(PhotoImportIssue.cancelled(URLError(.cancelled)))
        XCTAssertFalse(PhotoImportIssue.needsDownload(CocoaError(.fileWriteOutOfSpace)))
    }

    func testPortraitAndMirroredVideoBounds() throws {
        for c in [-1.0, 1.0] {
            let rotated = try XCTUnwrap(ImportGeometry.upright(width: 1920, height: 1080, a: 0, b: 1, c: c, d: 0))
            XCTAssertEqual(rotated.width, 1080)
            XCTAssertEqual(rotated.height, 1920)
        }
        let tilted = try XCTUnwrap(ImportGeometry.upright(width: 100, height: 100, a: 0.6, b: 0.8, c: -0.8, d: 0.6))
        XCTAssertEqual(tilted.width, 140)
        XCTAssertEqual(tilted.height, 140)
        XCTAssertNil(ImportGeometry.upright(width: .nan, height: 100, a: 1, b: 0, c: 0, d: 1))
    }
}
