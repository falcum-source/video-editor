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
            try Data("old".utf8).write(to: store.mediaFolder(project.id).appendingPathComponent(file.fileName))
            self.project = project
            self.store = store
        }

        var take: URL { store.mediaFolder(project.id).appendingPathComponent("take.mov") }

        func runner(succeeding: Bool = false) -> ExportQueueRunner {
            ExportQueueRunner(store: store, folder: root.appendingPathComponent("Queue"),
                              outputFolder: root.appendingPathComponent("Exports"),
                              applicationState: { self.state }) { _, settings, url in
                self.launched.append(settings)
                let job = ExportJob(kind: .video)
                if succeeding {
                    job.start(work: {
                        ExportJob.PreparedWork(url: url, estimatedBytes: 3) { _ in
                            try Data(contentsOf: self.take).write(to: url)
                        }
                    })
                } else {
                    job.fail(self.error)
                }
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

    func testInterruptedAndWaitingJobsRejectReplacedSourceButFreshJobFinishes() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let runner = f.runner()
        runner.pause()
        let master = try runner.add(project: f.project, settings: .init(codec: .hevc), title: "Master")
        let delivery = try runner.add(project: f.project, settings: .init(), title: "Delivery")
        f.error = CancellationError()
        runner.resume()
        runner.pause()
        runner.background.onExpired?()
        try await f.settle(runner)
        XCTAssertEqual(runner.queue.waiting.map(\.id), [master.id, delivery.id])

        try Data("new".utf8).write(to: f.take, options: .atomic)
        let reopened = f.runner(succeeding: true)
        reopened.startIfNeeded()
        let fresh = try reopened.add(project: f.project, settings: .init(), title: "New")
        reopened.resume()
        let deadline = Date().addingTimeInterval(5)
        while reopened.queue.hasPending && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        for id in [master.id, delivery.id] {
            guard case .failed(let reason) = reopened.queue.item(id)?.status else { return XCTFail("Used replacement") }
            XCTAssertTrue(reason.contains("take.mov"))
        }
        XCTAssertEqual(f.launched, [master.settings, fresh.settings])
        let newFile = try XCTUnwrap(reopened.fileURL(for: XCTUnwrap(reopened.queue.item(fresh.id))))
        XCTAssertEqual(try Data(contentsOf: newFile), Data("new".utf8))
        reopened.retry(master.id)
        XCTAssertEqual(f.launched.count, 2)
    }

    func testReplacementWhileRenderingIsNeverPublished() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let runner = f.runner(succeeding: true)
        let item = try runner.add(project: f.project, settings: .init(), title: "Master")
        XCTAssertNotNil(runner.job)
        try Data("new".utf8).write(to: f.take, options: .atomic)
        try await f.settle(runner)
        guard case .failed = runner.queue.item(item.id)?.status else { return XCTFail("Published replacement") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: runner.outputFolder.path), [])
    }

    func testMovedOutputNameStaysReservedAndReplacementCannotBeSharedOrDeleted() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let runner = f.runner(succeeding: true)
        let first = try runner.add(project: f.project, settings: .init(), title: "Master")
        try await f.settle(runner)
        let prior = try XCTUnwrap(runner.queue.item(first.id))
        let original = try XCTUnwrap(runner.fileURL(for: prior))
        let visibleRow = try XCTUnwrap(runner.publishedFile(for: prior))
        try FileManager.default.moveItem(at: original, to: f.root.appendingPathComponent("Moved"))
        let reopened = f.runner(succeeding: true)
        let second = try reopened.add(project: f.project, settings: .init(), title: "Master")
        try await f.settle(reopened)
        let next = try XCTUnwrap(reopened.fileURL(for: XCTUnwrap(reopened.queue.item(second.id))))
        XCTAssertNotEqual(next.lastPathComponent, original.lastPathComponent)
        XCTAssertNil(reopened.fileURL(for: prior))
        try Data("new".utf8).write(to: original, options: .atomic)
        XCTAssertNil(reopened.fileURL(for: prior))
        do {
            _ = try await VerifiedShare.prepare([visibleRow])
            XCTFail("An old share action must not expose another movie")
        } catch VerifiedShare.Failure.changed {}
        reopened.remove(first.id, deleteFile: true)
        XCTAssertEqual(try Data(contentsOf: original), Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf: next), Data("old".utf8))
    }

    func testSourceChecksExcludeUnrelatedTimelineRanges() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let other = MediaItem(name: "Other", kind: .video, fileName: "other.mov", duration: Time(seconds: 2),
                              width: 640, height: 360, frameRate: .fps30)
        f.project.media.append(other)
        let track = f.project.tracks[0].id
        try f.project.append(media: other.id, toTrack: track)
        var settings = ExportSettings()
        settings.range = .range(TimeRange(start: .zero, duration: Time(seconds: 0.5)))
        let folder = f.store.mediaFolder(f.project.id)
        let files = try ExportQueueFiles(project: f.project, settings: settings, folder: folder)
        XCTAssertNil(files.problem(in: folder))
        let whole = try ExportQueueFiles(project: f.project, settings: .init(), folder: folder)
        try Data("new".utf8).write(to: folder.appendingPathComponent(other.fileName))
        XCTAssertNotNil(whole.problem(in: folder))
        XCTAssertNil(files.problem(in: folder))
    }

    func testLegacyQueueBindsPendingJobsAtOpenAndLeavesExistingFilesAlone() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let runner = f.runner(succeeding: true)
        let done = try ExportQueueItem(project: f.project, settings: .init(), title: "Previous")
        let pending = try ExportQueueItem(project: f.project, settings: .init(), title: "Waiting")
        var legacy = ExportQueue(items: [done, pending])
        legacy.start(done.id)
        legacy.finish(done.id, fileName: "Previous.mp4")
        legacy.isPaused = true
        for folder in [runner.outputFolder, runner.folder] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let file = runner.outputFolder.appendingPathComponent("Previous.mp4")
        let json = runner.folder.appendingPathComponent("queue.json")
        try Data("old".utf8).write(to: file)
        try ExportQueue.encode(legacy).write(to: json)
        runner.startIfNeeded()
        XCTAssertEqual(try ExportQueue.decode(Data(contentsOf: json)).items.map(\.id), [done.id, pending.id])
        XCTAssertNil(runner.fileURL(for: try XCTUnwrap(runner.queue.item(done.id))))
        runner.remove(done.id, deleteFile: true)
        XCTAssertEqual(try Data(contentsOf: file), Data("old".utf8))
        try Data("new".utf8).write(to: f.take, options: .atomic)
        runner.resume()
        XCTAssertTrue(f.launched.isEmpty)
        guard case .failed = runner.queue.item(pending.id)?.status else { return XCTFail("Used replacement") }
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
