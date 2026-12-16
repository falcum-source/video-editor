import AVFoundation
import EditorCore
import UIKit
import XCTest
@testable import Editor

/// Exercise the actual queue and its saved snapshots without filling the device
/// or requiring HEVC encoding on the simulator.
@MainActor
final class ExportQueueRecoveryTests: XCTestCase {
    @MainActor
    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store: ProjectStore
        var project: Project
        var state = UIApplication.State.active
        var error: Error = ExportError.failed("Offline recording")
        var launched: [ExportSettings] = []

        init() throws {
            let store = ProjectStore(root: root.appendingPathComponent("Projects"))
            var project = try store.create(name: "Interview")
            project.settings.dynamicRange = .hlg
            let file = MediaItem(name: "Take", kind: .video, fileName: "take.mov", duration: Time(seconds: 1),
                                 width: 640, height: 360, frameRate: .fps30, hasAudio: true)
            project.media = [file]
            try project.append(media: file.id, toTrack: project.tracks[0].id)
            try store.save(project)
            self.project = project
            self.store = store
        }

        func runner() -> ExportQueueRunner {
            ExportQueueRunner(store: store, folder: root.appendingPathComponent("Queue"),
                              outputFolder: root.appendingPathComponent("Exports"),
                              applicationState: { self.state }) { _, settings, _ in
                self.launched.append(settings)
                let job = ExportJob(kind: .video)
                job.fail(self.error)
                return job
            }
        }

        func settle(_ runner: ExportQueueRunner) async throws {
            let deadline = Date().addingTimeInterval(5)
            while runner.job != nil && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertNil(runner.job)
        }

        func cleanUp() { try? FileManager.default.removeItem(at: root) }
    }

    func testFullDiskPreservesBatchAndHDRSettingsAcrossRelaunch() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let runner = f.runner()
        runner.pause()
        let master = ExportSettings(codec: .hevc, audio: .pcm, dynamicRange: .project)
        let silent = ExportSettings(codec: .h264, audio: .none)
        let first = try runner.add(project: f.project, settings: master, title: "Master", presetID: "master")
        let second = try runner.add(project: f.project, settings: silent, title: "Silent")
        f.error = ExportError.notEnoughSpace(needed: 300_000_000, free: 1)
        runner.resume()
        try await f.settle(runner)
        XCTAssertTrue(runner.queue.isPaused)
        XCTAssertNotNil(runner.destinationWarning)
        XCTAssertEqual(f.launched, [master])
        XCTAssertEqual(runner.queue.waiting.map(\.id), [first.id, second.id])
        XCTAssertEqual(runner.queue.items.map(\.attempts), [0, 0])

        var changed = f.project
        changed.settings.dynamicRange = .sdr
        try f.store.save(changed)
        let reopened = f.runner()
        reopened.startIfNeeded()
        XCTAssertTrue(reopened.queue.isPaused)
        let saved = try XCTUnwrap(reopened.queue.item(first.id))
        XCTAssertEqual(saved.presetID, "master")
        let export = try saved.settings.resolved(for: XCTUnwrap(saved.snapshot))
        XCTAssertEqual(export.dynamicRange, .hlg)
        XCTAssertEqual(export.audio, .pcm)
        XCTAssertEqual(export.fileType, .mov)
        let other = try XCTUnwrap(reopened.queue.item(second.id))
        XCTAssertEqual(other.settings, silent)
        let preview = try other.settings.resolved(for: XCTUnwrap(other.snapshot))
        XCTAssertEqual(preview.dynamicRange, .sdr)
        XCTAssertEqual(preview.audio, .none)
        reopened.resume()
        try await f.settle(reopened)
        XCTAssertEqual(f.launched, [master, master])
    }

    func testUnsavedQueueWaitsForSuccessfulWrite() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let runner = f.runner()
        runner.pause()
        let file = runner.folder.appendingPathComponent("queue.json")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let item = try runner.add(project: f.project, settings: ExportSettings(), title: "Master")
        runner.resume()
        XCTAssertTrue(runner.canRetrySave)
        XCTAssertTrue(f.launched.isEmpty)
        XCTAssertEqual(runner.queue.waiting.map(\.id), [item.id])
        try FileManager.default.removeItem(at: file)
        runner.retrySave()
        try await f.settle(runner)
        XCTAssertNil(runner.persistenceWarning)
        XCTAssertEqual(f.launched.count, 1)
        let saved = try ExportQueue.decode(Data(contentsOf: file))
        XCTAssertEqual(saved.item(item.id)?.status, .failed("Offline recording"))
    }

    func testSystemExpirationWaitsForForegroundAndPreservesActualFailure() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let runner = f.runner()
        f.error = CancellationError()
        let item = try runner.add(project: f.project, settings: ExportSettings(), title: "Master")
        f.state = .background
        runner.background.onExpired?()
        try await f.settle(runner)
        XCTAssertEqual(runner.queue.item(item.id)?.status, .waiting)
        XCTAssertEqual(runner.queue.item(item.id)?.attempts, 1)
        XCTAssertEqual(f.launched.count, 1)
        f.state = .active
        f.error = ExportError.failed("Missing microphone")
        runner.resume()
        try await f.settle(runner)
        XCTAssertEqual(runner.queue.item(item.id)?.status, .failed("Missing microphone"))
        XCTAssertEqual(runner.queue.item(item.id)?.attempts, 2)
    }

    func testImmediateRetryIgnoresLateDiskFailureFromCancelledAttempt() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let runner = f.runner()
        f.error = ExportError.notEnoughSpace(needed: 10, free: 1)
        let item = try runner.add(project: f.project, settings: ExportSettings(), title: "Master")
        // The failed writer has finished, but the runner has not yet processed
        // its completion. The same item ID is already waiting for a fresh try.
        runner.cancel(item.id)
        f.error = ExportError.failed("Offline recording")
        runner.retry(item.id)
        let deadline = Date().addingTimeInterval(5)
        while runner.queue.hasPending && !runner.queue.isPaused && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(runner.queue.isPaused)
        XCTAssertNil(runner.destinationWarning)
        XCTAssertEqual(f.launched.count, 2)
        XCTAssertEqual(runner.queue.item(item.id)?.status, .failed("Offline recording"))
        XCTAssertEqual(runner.queue.item(item.id)?.attempts, 1)
    }

    func testStorageErrorsAreDistinctFromRendererInterruptions() async {
        let disk = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.diskFull.rawValue)
        let nested = NSError(domain: "Writer", code: 1, userInfo: [NSUnderlyingErrorKey: POSIXError(.ENOSPC)])
        for error in [disk, nested, CocoaError(.fileWriteOutOfSpace) as NSError] {
            let failure = ExportRenderer.Failure.writing(error)
            XCTAssertTrue(ExportError.isStorageFull(failure))
            XCTAssertFalse(ExportError.canRestartAfterSuspension(failure))
        }
        XCTAssertFalse(ExportError.canRestartAfterSuspension(ExportError.failed("Missing microphone")))
        XCTAssertTrue(ExportError.canRestartAfterSuspension(ExportRenderer.Failure.reading(nil)))
    }
}
