import EditorCore
import XCTest
@testable import Editor

/// Local files and scripted provider states only. Never connect to iCloud Drive.
final class CloudDownloadTests: XCTestCase {
    func testMaterializingArchiveAppearsOnceAndFailedFolderReadIsNotEmpty() async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: folder) }
        XCTAssertThrowsError(try CloudArchives.list(in: folder))
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let archive = folder.appendingPathComponent("Trip.destinova", isDirectory: false)
        try files.createDirectory(at: folder.appendingPathComponent("Folder.destinova"), withIntermediateDirectories: true)
        try Data([0]).write(to: folder.appendingPathComponent(".Trip.destinova.icloud"))
        let pending = try CloudArchives.list(in: folder)
        XCTAssertEqual(pending.map(\.url), [archive])
        XCTAssertFalse(try XCTUnwrap(pending.first).isDownloaded)
        XCTAssertNil(pending.first?.byteCount)
        try Data([1, 2, 3]).write(to: archive)
        let ready = try CloudArchives.list(in: folder)
        XCTAssertEqual(ready.map(\.url), [archive])
        XCTAssertEqual(ready.first?.byteCount, 3)
        XCTAssertEqual(try CloudArchives.state(of: archive, requireCloud: false), .current)
        XCTAssertEqual(try CloudArchives.state(of: archive, requireCloud: true), .pending)
    }

    func testFailedDownloadCanRetryAndConflictNeverOpensAnOlderCopy() async throws {
        var states: [CloudArchives.DownloadState] = [.failed, .failed, .current]
        var starts = 0
        try await CloudArchives.waitForDownload(timeout: 1, read: { states.removeFirst() }, start: { starts += 1 })
        XCTAssertEqual(starts, 1)
        XCTAssertTrue(states.isEmpty)
        do {
            try await CloudArchives.waitForDownload(timeout: 0, read: { .conflict }, start: { starts += 1 })
            XCTFail("Never silently pick a revision")
        } catch CloudArchives.Failure.conflict {}
        XCTAssertEqual(starts, 1)
        // An updated remote version can arrive after the download completed,
        // before the coordinated read starts.
        XCTAssertThrowsError(try CloudArchives.checkForImport(.pending))
        XCTAssertThrowsError(try CloudArchives.checkForImport(.conflict))
        XCTAssertThrowsError(try CloudArchives.checkForImport(.failed))
        XCTAssertNoThrow(try CloudArchives.checkForImport(.current))
    }

    func testOfflineAndCancelledDownloadsStopBeforeImport() async throws {
        do {
            try await CloudArchives.waitForDownload(timeout: 0, read: { .pending }, start: {})
            XCTFail("No current version")
        } catch CloudArchives.Failure.downloadTimedOut {}
        do {
            try await CloudArchives.waitForDownload(timeout: 60, read: { .failed }, start: {})
            XCTFail("An explicit provider failure should return promptly")
        } catch CloudArchives.Failure.notCurrent {}
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await CloudArchives.waitForDownload(timeout: 60, read: { .current },
                                                    start: { XCTFail("Cancelled before downloading") })
        }
        do {
            try await task.value
            XCTFail("Cached files still respect cancellation")
        } catch is CancellationError {}
    }
}
