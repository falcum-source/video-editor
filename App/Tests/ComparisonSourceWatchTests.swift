import EditorCore
import Observation
import XCTest
@testable import Editor

final class ComparisonSourceWatchTests: XCTestCase {
    @MainActor
    private func fixture(_ url: URL) async throws -> ComparisonRequest {
        try Data([7, 6, 5]).write(to: url, options: .atomic)
        let identity = await MediaFileIdentity.read(url)
        let item = MediaItem(name: "Before", kind: .image, fileName: url.lastPathComponent, duration: .zero)
        let clip = Clip(mediaID: item.id, start: .zero, duration: Time(seconds: 5))
        return ComparisonRequest(source: .original, projectID: UUID(), path: [], settings: ProjectSettings(),
                                 clip: clip, item: item, time: .zero, url: url,
                                 revision: try XCTUnwrap(identity), load: nil, reverseLoad: nil)
    }

    @MainActor
    func testAlreadyDisplayedStillExpiresOnceEvenWithoutAnotherSeek() async throws {
        for replace in [true, false] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            let request = try await fixture(url)
            let invalidated = expectation(description: "Before frame removed")
            invalidated.assertForOverFulfill = true
            let watch = try await request.watchSource()
            let current = withObservationTracking { watch.isCurrent } onChange: {
                invalidated.fulfill()
            }
            XCTAssertTrue(current)
            if replace {
                try Data([1, 2, 3]).write(to: url, options: .atomic)
            } else {
                let handle = try FileHandle(forWritingTo: url)
                try handle.write(contentsOf: Data([0]))
                try handle.close()
            }
            let result = await XCTWaiter.fulfillment(of: [invalidated], timeout: 4)
            XCTAssertEqual(result, .completed)
            XCTAssertFalse(watch.isCurrent)
        }
    }

    @MainActor
    func testCannotWatchNewRecordingAtOldPathOrDeletedSource() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let request = try await fixture(url)
        try Data([7, 6, 5]).write(to: url, options: .atomic)
        for missing in [false, true] {
            if missing { try FileManager.default.removeItem(at: url) }
            do {
                _ = try await request.watchSource()
                XCTFail("Accepted an unavailable source")
            } catch ComparisonError.sourceChanged {}
        }
    }

    @MainActor
    func testCancelledPreparationAndReleasedResponseLeaveNoLiveToken() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let request = try await fixture(url)
        let task = Task { @MainActor in
            try await request.watchSource()
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Watch escaped a cancelled comparison")
        } catch is CancellationError {}
        weak var released: ComparisonSourceWatch?
        do {
            let watch = try await request.watchSource()
            released = watch
            XCTAssertTrue(watch.isCurrent)
        }
        XCTAssertNil(released)
        try FileManager.default.removeItem(at: url)
    }
}
