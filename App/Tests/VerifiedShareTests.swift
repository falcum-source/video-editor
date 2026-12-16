import Foundation
import XCTest
@testable import Editor

final class VerifiedShareTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func publish(_ name: String) throws -> PublishedFile {
        let url = root.appendingPathComponent(name)
        try Data("edited".utf8).write(to: url)
        return PublishedFile(url: url, token: try XCTUnwrap(MediaFileIdentity.readOnWorker(url)).renderToken)
    }

    func testLateReadSeesOnlyTheReviewedMovieAndNeverItsReplacement() async throws {
        let movie = try publish("Interview.mov")
        let prepared = try await VerifiedShare.prepare([movie])
        let url = try XCTUnwrap(prepared.urls.first)
        XCTAssertEqual(url.lastPathComponent, movie.url.lastPathComponent)
        XCTAssertNotEqual(url.deletingLastPathComponent(), root)
        try Data("secret".utf8).write(to: movie.url, options: .atomic)
        // A previously captured public URL would now expose the replacement.
        XCTAssertEqual(try Data(contentsOf: movie.url), Data("secret".utf8))
        try withExtendedLifetime(prepared) {
            XCTAssertEqual(try Data(contentsOf: url), Data("edited".utf8))
        }
        do {
            _ = try await VerifiedShare.prepare([movie])
            XCTFail("A stale row prepared the replacement")
        } catch VerifiedShare.Failure.changed {}
    }

    func testFailureOrCancellationCleansUpEntireBatch() async throws {
        for cancel in [false, true] {
            let first = try publish("Interview.mov")
            let second = try publish("Voice.wav")
            let marker = root.appendingPathComponent("Location")
            let operation = Task {
                try await VerifiedShare.prepare([first, second]) { source, destination in
                    if source == second.url {
                        try? destination.deletingLastPathComponent().path.write(to: marker, atomically: true, encoding: .utf8)
                        if cancel { withUnsafeCurrentTask { $0?.cancel() } }
                        else { try? Data("secret".utf8).write(to: source, options: .atomic) }
                    }
                    return false
                }
            }
            do {
                _ = try await operation.value
                XCTFail("A partial share escaped")
            } catch is CancellationError { XCTAssertTrue(cancel) }
            catch VerifiedShare.Failure.changed { XCTAssertFalse(cancel) }
            let path = try String(contentsOf: marker, encoding: .utf8)
            XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        }
    }

    func testSuccessfulCopyLivesThroughTheActivityAndReleasesItsPrivateFolder() async throws {
        let movie = try publish("Interview.mov")
        var activity: VerifiedShare? = try await VerifiedShare.prepare([movie]) { source, target in
            // Exercise the success path even on filesystems without copy-on-write.
            do { try FileManager.default.copyItem(at: source, to: target); return true }
            catch { XCTFail(error.localizedDescription); return false }
        }
        let url = try XCTUnwrap(activity?.urls.first)
        try FileManager.default.removeItem(at: movie.url)
        XCTAssertEqual(try Data(contentsOf: url), Data("edited".utf8))
        let folder = url.deletingLastPathComponent()
        activity = nil
        let deadline = ContinuousClock.now + .seconds(5)
        while FileManager.default.fileExists(atPath: folder.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testNoUnboundedFallbackWhenCloningIsUnavailable() async throws {
        let movie = try publish("Interview.mov")
        let handle = try FileHandle(forWritingTo: movie.url)
        try handle.truncate(atOffset: 80 << 20)
        try handle.close()
        let file = PublishedFile(url: movie.url, token: try XCTUnwrap(MediaFileIdentity.readOnWorker(movie.url)).renderToken)
        do {
            _ = try await VerifiedShare.prepare([file], copyOnWrite: { _, _ in false })
            XCTFail("A full-size duplicate was made")
        } catch VerifiedShare.Failure.needsFiles {}
    }

    func testSameNamedDirectExportsKeepSeparateBytesThroughRelease() async throws {
        let first = try TemporaryExport(in: root)
        defer { withExtendedLifetime(first) {} }
        let shared = first.folder.appendingPathComponent("Interview.mp4")
        let approved = Data("approved".utf8)
        try approved.write(to: shared)
        var second: TemporaryExport? = try TemporaryExport(in: root)
        let privateFolder = try XCTUnwrap(second?.folder)
        let interrupted = privateFolder.appendingPathComponent("Interview.mp4")
        XCTAssertNotEqual(shared, interrupted)
        XCTAssertEqual(try Data(contentsOf: shared), approved)
        try Data("unreviewed".utf8).write(to: interrupted)
        XCTAssertEqual(try Data(contentsOf: shared), approved)
        second = nil
        let deadline = ContinuousClock.now + .seconds(5)
        while FileManager.default.fileExists(atPath: privateFolder.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: privateFolder.path))
        XCTAssertEqual(try Data(contentsOf: shared), approved)
    }

    func testRestartCleansOnlyExpiredFlatShareFoldersAndKeepsNearbyPrefixes() throws {
        let manager = FileManager.default
        let now = Date().addingTimeInterval(48 * 60 * 60)
        func makeFolder(_ name: String = "Share-" + UUID().uuidString) throws -> URL {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        }
        func staged(_ folder: URL) throws -> URL {
            let file = folder.appendingPathComponent("Clip.mov")
            try Data([1, 2, 3]).write(to: file)
            return file
        }
        let interrupted = try makeFolder(TemporaryExport.prefix + UUID().uuidString)
        for number in 1...65 {
            try Data([1]).write(to: interrupted.appendingPathComponent("frame-\(number).png"))
        }
        let recentExport = try staged(makeFolder(TemporaryExport.prefix + UUID().uuidString))
        let abandoned = try makeFolder()
        _ = try staged(abandoned)
        try Data([4]).write(to: abandoned.appendingPathComponent("Take.wav"))
        let empty = try makeFolder()
        let recent = try makeFolder()
        let current = try staged(recent)
        let updating = try staged(makeFolder())
        let recentDate = now.addingTimeInterval(-23 * 60 * 60)
        for url in [recent, updating, recentExport] {
            try manager.setAttributes([.modificationDate: recentDate], ofItemAtPath: url.path)
        }
        let partial = try staged(makeFolder("Nearby-" + String(repeating: "a", count: 64)))
        let saved = try staged(makeFolder("Received-" + UUID().uuidString))
        let unknown = try staged(makeFolder("Share-" + UUID().uuidString + "-extra"))
        let nested = try makeFolder()
        let withSubfolder = try staged(nested)
        try manager.createDirectory(at: nested.appendingPathComponent("Media"), withIntermediateDirectories: false)
        let other = try makeFolder()
        let withLink = try staged(other)
        try manager.createSymbolicLink(at: other.appendingPathComponent("alias"), withDestinationURL: partial)
        let linkedFolder = root.appendingPathComponent("Share-" + UUID().uuidString)
        try manager.createSymbolicLink(at: linkedFolder, withDestinationURL: saved.deletingLastPathComponent())

        VerifiedShare.removeAbandonedCopies(in: root, now: now)
        XCTAssertFalse(manager.fileExists(atPath: interrupted.path))
        XCTAssertFalse(manager.fileExists(atPath: abandoned.path))
        XCTAssertFalse(manager.fileExists(atPath: empty.path))
        XCTAssertTrue(manager.fileExists(atPath: linkedFolder.path))
        for file in [current, updating, recentExport, partial, saved, unknown, withSubfolder, withLink] {
            XCTAssertEqual(try Data(contentsOf: file), Data([1, 2, 3]))
        }
    }

    func testPrivateCopyErrorsNeverDisplayProviderDetails() {
        let provider = NSError(domain: "Provider", code: 123,
                               userInfo: [NSLocalizedDescriptionKey: "private-name.mov?access=private-token"])
        XCTAssertFalse(VerifiedShare.message(for: provider).contains("private-name"))
        XCTAssertFalse(VerifiedShare.message(for: provider).contains("private-token"))
        XCTAssertTrue(VerifiedShare.message(for: CocoaError(.fileWriteOutOfSpace)).contains("Free space"))
        XCTAssertTrue(VerifiedShare.message(for: POSIXError(.ENOSPC)).contains("Free space"))
        XCTAssertEqual(VerifiedShare.message(for: VerifiedShare.Failure.changed),
                       VerifiedShare.Failure.changed.errorDescription)
    }
}
