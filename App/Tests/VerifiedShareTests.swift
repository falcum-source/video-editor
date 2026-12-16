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
}
