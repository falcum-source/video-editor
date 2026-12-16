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

    func testQueueRejectsSubstitutionBetweenCensorReviewAndAdd() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let item = try XCTUnwrap(f.project.media.first)
        let opened = try XCTUnwrap(MediaFileIdentity.readOnWorker(f.take))
        let word = TranscriptWord(text: "secret", start: Time(seconds: 0.2), duration: Time(seconds: 0.4))
        let files = [item.id: Transcript(mediaID: item.id, locale: "en", words: [word])]
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let hit = try XCTUnwrap(f.project.censorHits(files, cleanup: cleanup).first)
        try f.project.autoCensor(files, choices: [hit.id: .mute], cleanup: cleanup, pitch: 880, level: 0.35)
        let clip = try XCTUnwrap(f.project.videoTracks.first?.clips.first)
        _ = try f.project.nest(clipIDs: [clip.id], name: "Interview")
        try f.project.append(media: item.id, toTrack: f.project.videoTracks[0].id)
        let runner = f.runner()
        runner.pause()
        try Data("new".utf8).write(to: f.take, options: .atomic)
        var settings = ExportSettings()
        settings.range = .range(TimeRange(start: .zero, duration: Time(seconds: 0.5)))
        for export in [settings, ExportSettings()] {
            XCTAssertThrowsError(try runner.add(project: f.project, settings: export, title: "Review",
                                                openedRevision: { _ in opened })) { error in
                XCTAssertTrue(error.localizedDescription.contains("take.mov"))
            }
        }
        XCTAssertTrue(runner.queue.items.isEmpty)
        XCTAssertTrue(f.launched.isEmpty)
        let current = try XCTUnwrap(MediaFileIdentity.readOnWorker(f.take))
        XCTAssertThrowsError(try runner.add(project: f.project, settings: .init(), title: "Unreviewed") { _ in current })
        let reviews = f.store.recordingReviews(f.project.id)
        try reviews.prepare(.init(item, .audio), revision: current, in: f.store.mediaFolder(f.project.id),
                            expected: reviews.read()).publish()
        var checked: [UUID] = []
        _ = try runner.add(project: f.project, settings: .init(), title: "Reviewed") { source in
            checked.append(source.id)
            return current
        }
        XCTAssertEqual(checked, [item.id])
    }

    func testQueueChecksEachAliasAndDoesNotRebindWhenOriginalChangesDuringReview() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let folder = f.store.mediaFolder(f.project.id)
        let first = try XCTUnwrap(f.project.media.first)
        let alias = MediaItem(name: "Alias", kind: .video, fileName: first.fileName, duration: first.duration,
                              width: 640, height: 360, frameRate: .fps30)
        f.project.media.append(alias)
        try f.project.append(media: alias.id, toTrack: f.project.videoTracks[0].id)
        let current = try XCTUnwrap(MediaFileIdentity.readOnWorker(f.take))
        XCTAssertThrowsError(try ExportQueueFiles(project: f.project, settings: .init(), folder: folder) { item in
            item.id == first.id ? current : nil
        })
        var settings = ExportSettings()
        settings.range = .range(TimeRange(start: .zero, duration: Time(seconds: 0.5)))
        let take = f.take
        let binding = try ExportQueueFiles(project: f.project, settings: settings, folder: folder) { item in
            XCTAssertEqual(item.id, first.id)
            do { try Data("new".utf8).write(to: take, options: .atomic) }
            catch { XCTFail(error.localizedDescription) }
            return current
        }
        XCTAssertNotNil(binding.problem(in: folder))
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

    func testRestartAfterPublicationNeverDuplicatesOrClaimsAReplacement() async throws {
        for replaced in [false, true] {
            let f = try Fixture()
            defer { f.cleanUp() }
            let runner = f.runner(succeeding: true)
            runner.pause()
            let item = try runner.add(project: f.project, settings: .init(), title: "Master")
            let file = runner.folder.appendingPathComponent("queue.json")
            var saved = try ExportQueueArchive.decode(Data(contentsOf: file))
            saved.queue.isPaused = false
            saved.queue.start(item.id)
            let movie = runner.outputFolder.appendingPathComponent("Master.mp4")
            try FileManager.default.createDirectory(at: runner.outputFolder, withIntermediateDirectories: true)
            try Data("old".utf8).write(to: movie)
            let token = try XCTUnwrap(MediaFileIdentity.readOnWorker(movie)).renderToken
            saved.files[item.id]?.publishing = .init(name: movie.lastPathComponent, token: token)
            try saved.data().write(to: file, options: .atomic)
            if replaced { try Data("new".utf8).write(to: movie, options: .atomic) }

            let reopened = f.runner(succeeding: true)
            reopened.startIfNeeded()
            try await f.settle(reopened)
            XCTAssertTrue(f.launched.isEmpty)
            let result = try XCTUnwrap(reopened.queue.item(item.id))
            XCTAssertNil(try ExportQueueArchive.decode(Data(contentsOf: file)).files[item.id]?.publishing)
            if replaced {
                guard case .failed(let message) = result.status else { return XCTFail("Claimed unverified movie") }
                XCTAssertTrue(message.contains(movie.lastPathComponent))
                XCTAssertNil(reopened.publishedFile(for: result))
                reopened.remove(item.id, deleteFile: true)
                XCTAssertEqual(try Data(contentsOf: movie), Data("new".utf8))
            } else {
                XCTAssertEqual(result.status, .finished(fileName: movie.lastPathComponent))
                XCTAssertEqual(reopened.fileURL(for: result), movie)
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: runner.outputFolder.path),
                           [movie.lastPathComponent])
        }
    }

    func testRestartBeforeMoveRendersAgainWithoutOverwritingAnOccupiedName() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let runner = f.runner(succeeding: true)
        runner.pause()
        let item = try runner.add(project: f.project, settings: .init(), title: "Master")
        let file = runner.folder.appendingPathComponent("queue.json")
        var saved = try ExportQueueArchive.decode(Data(contentsOf: file))
        saved.queue.isPaused = false
        saved.queue.start(item.id)
        let work = runner.folder.appendingPathComponent("Rendering")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let stage = work.appendingPathComponent(item.id.uuidString).appendingPathExtension(item.settings.effectiveFileType.fileExtension)
        try Data("render".utf8).write(to: stage)
        let token = try XCTUnwrap(MediaFileIdentity.readOnWorker(stage)).renderToken
        let movie = runner.outputFolder.appendingPathComponent("Interview - Master.mp4")
        saved.files[item.id]?.publishing = .init(name: movie.lastPathComponent, token: token)
        try saved.data().write(to: file, options: .atomic)
        try FileManager.default.createDirectory(at: runner.outputFolder, withIntermediateDirectories: true)
        try Data("other".utf8).write(to: movie)

        let reopened = f.runner(succeeding: true)
        reopened.startIfNeeded()
        try await f.settle(reopened)
        XCTAssertEqual(f.launched.count, 1)
        let result = try XCTUnwrap(reopened.queue.item(item.id))
        let exported = try XCTUnwrap(reopened.fileURL(for: result))
        XCTAssertNotEqual(exported, movie)
        XCTAssertEqual(try Data(contentsOf: movie), Data("other".utf8))
        XCTAssertEqual(try Data(contentsOf: exported), Data("old".utf8))
    }

    func testFailureToRecordPublicationPausesBeforeMovingTheMovie() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let runner = f.runner(succeeding: true)
        let item = try runner.add(project: f.project, settings: .init(), title: "Master")
        // Block queue writes after the running snapshot was saved, before
        // yielding the main actor to the prepared export's completion.
        let file = runner.folder.appendingPathComponent("queue.json")
        let manager = FileManager.default
        try manager.moveItem(at: file, to: runner.folder.appendingPathComponent("saved.json"))
        try manager.createDirectory(at: file, withIntermediateDirectories: false)
        try await f.settle(runner)
        XCTAssertTrue(runner.canRetrySave)
        XCTAssertTrue(runner.queue.isPaused)
        XCTAssertEqual(runner.queue.item(item.id)?.status, .waiting)
        XCTAssertEqual(runner.queue.item(item.id)?.attempts, 0)
        XCTAssertTrue(try manager.contentsOfDirectory(atPath: runner.outputFolder.path).isEmpty)
        try manager.removeItem(at: file)
        runner.retrySave()
        runner.resume()
        try await f.settle(runner)
        XCTAssertNil(runner.persistenceWarning)
        XCTAssertNotNil(runner.fileURL(for: try XCTUnwrap(runner.queue.item(item.id))))
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: runner.outputFolder.path).count, 1)
    }

    func testInvalidPublicationPathAndCancelledRowDoNotBlockTheNextJob() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let runner = f.runner(succeeding: true)
        runner.pause()
        let first = try runner.add(project: f.project, settings: .init(), title: "Master")
        let cancelled = try runner.add(project: f.project, settings: .init(), title: "Cancelled")
        let next = try runner.add(project: f.project, settings: .init(), title: "Next")
        let file = runner.folder.appendingPathComponent("queue.json")
        var saved = try ExportQueueArchive.decode(Data(contentsOf: file))
        saved.queue.isPaused = false
        saved.queue.start(first.id)
        saved.queue.cancel(cancelled.id)
        let outside = f.root.appendingPathComponent("Private.mov")
        try Data("keep".utf8).write(to: outside)
        try FileManager.default.createDirectory(at: runner.outputFolder, withIntermediateDirectories: true)
        let token = try XCTUnwrap(MediaFileIdentity.readOnWorker(outside)).renderToken
        for id in [first.id, cancelled.id] {
            saved.files[id]?.publishing = .init(name: "../Private.mov", token: token)
        }
        try saved.data().write(to: file, options: .atomic)

        let reopened = f.runner(succeeding: true)
        reopened.startIfNeeded()
        try await f.settle(reopened)
        guard case .failed(let message) = reopened.queue.item(first.id)?.status else { return XCTFail("Unsafe path") }
        XCTAssertFalse(message.contains("Private.mov"))
        XCTAssertEqual(reopened.queue.item(cancelled.id)?.status, .cancelled)
        XCTAssertEqual(f.launched.count, 1)
        XCTAssertNotNil(reopened.fileURL(for: try XCTUnwrap(reopened.queue.item(next.id))))
        reopened.remove(first.id, deleteFile: true)
        reopened.remove(cancelled.id, deleteFile: true)
        XCTAssertEqual(try Data(contentsOf: outside), Data("keep".utf8))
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
        XCTAssertEqual(reopened.destinationWarning, runner.destinationWarning)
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
        XCTAssertNil(reopened.destinationWarning)
        try await f.settle(reopened)
        XCTAssertEqual(f.launched, [master, master])
        reopened.cancel(first.id)
        reopened.cancel(second.id)
        let paused = f.runner()
        paused.startIfNeeded()
        XCTAssertTrue(paused.queue.isPaused)
        XCTAssertNil(paused.destinationWarning)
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

    func testCancelDuringColdReviewLoadNeverReservesTheRenderer() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let runner = f.runner(succeeding: true)
        runner.pause()
        let first = try runner.add(project: f.project, settings: .init(), title: "Cancel")
        let next = try runner.add(project: f.project, settings: .init(), title: "Keep")
        let file = f.store.recordingReviews(f.project.id).file
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Even a large damaged record must not affect unrelated unprotected clips.
        try Data(repeating: 0x20, count: 256 << 10).write(to: file)
        runner.resume()
        runner.cancel(first.id)
        XCTAssertTrue(f.launched.isEmpty)
        let limit = Date().addingTimeInterval(5)
        while runner.queue.hasPending && Date() < limit { try await Task.sleep(nanoseconds: 10_000_000) }
        try await f.settle(runner)
        XCTAssertEqual(runner.queue.item(first.id)?.status, .cancelled)
        XCTAssertNotNil(runner.fileURL(for: try XCTUnwrap(runner.queue.item(next.id))))
        XCTAssertEqual(f.launched.count, 1)
    }

    func testCancelledWriterRemovedBeforeShutdownKeepsOnlyItsCleanupSlot() async throws {
        for clearHistory in [true, false] {
            let f = try Fixture()
            defer { f.cleanUp() }
            let runner = f.runner()
            let item = try runner.add(project: f.project, settings: .init(), title: "Master")
            let manager = FileManager.default
            let folder = runner.folder.appendingPathComponent("Rendering")
            let stage = folder.appendingPathComponent(item.id.uuidString)
                .appendingPathExtension(item.settings.effectiveFileType.fileExtension)
            let unrelated = folder.appendingPathComponent(UUID().uuidString + ".mov")
            let saved = runner.outputFolder.appendingPathComponent(stage.lastPathComponent)
            try Data("unfinished".utf8).write(to: stage)
            try Data("unrelated".utf8).write(to: unrelated)
            try Data("movie".utf8).write(to: saved)
            // Do not yield the main actor to the writer's completion callback.
            runner.cancel(item.id)
            if clearHistory { runner.removeDone() } else { runner.remove(item.id) }
            let file = runner.folder.appendingPathComponent("queue.json")
            let interrupted = try ExportQueueArchive.decode(Data(contentsOf: file))
            XCTAssertTrue(interrupted.queue.items.isEmpty)
            XCTAssertTrue(interrupted.files.isEmpty)
            XCTAssertEqual(interrupted.removedWork?.name, stage.lastPathComponent)
            let reopened = f.runner()
            reopened.startIfNeeded()
            XCTAssertNil(try ExportQueueArchive.decode(Data(contentsOf: file)).removedWork)
            XCTAssertTrue(reopened.queue.items.isEmpty)
            XCTAssertFalse(manager.fileExists(atPath: stage.path))
            XCTAssertEqual(try Data(contentsOf: unrelated), Data("unrelated".utf8))
            XCTAssertEqual(try Data(contentsOf: saved), Data("movie".utf8))
            try await f.settle(runner)
        }
    }

    func testOccupiedStageDirectoryNeverLaunchesOrDeletesItsContents() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let runner = f.runner(succeeding: true)
        runner.pause()
        let item = try runner.add(project: f.project, settings: .init(), title: "Master")
        let directory = runner.folder.appendingPathComponent("Rendering").appendingPathComponent(item.id.uuidString)
            .appendingPathExtension(item.settings.effectiveFileType.fileExtension)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("Keep.mov")
        try Data([7]).write(to: file)
        runner.resume()
        try await f.settle(runner)
        XCTAssertTrue(f.launched.isEmpty)
        guard case .failed = runner.queue.item(item.id)?.status else { return XCTFail("Occupied staging slot") }
        XCTAssertEqual(try Data(contentsOf: file), Data([7]))
    }

    func testCompetingFilesEntryAfterNameCheckKeepsBothMovies() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let stage = f.root.appendingPathComponent("render.mov")
        let destination = f.root.appendingPathComponent("Master.mov")
        try Data("new".utf8).write(to: stage)
        try Data("other".utf8).write(to: destination)
        XCTAssertFalse(try ExportQueueRunner.publish(stage, to: destination))
        XCTAssertEqual(try Data(contentsOf: destination), Data("other".utf8))
        let numbered = f.root.appendingPathComponent("Master 2.mov")
        XCTAssertTrue(try ExportQueueRunner.publish(stage, to: numbered))
        XCTAssertEqual(try Data(contentsOf: numbered), Data("new".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
    }

    func testDanglingOutputLinkIsReservedWithoutFailingTheRender() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let runner = f.runner(succeeding: true)
        let item = try runner.add(project: f.project, settings: .init(), title: "Master")
        let ext = item.settings.effectiveFileType.fileExtension
        let link = runner.outputFolder.appendingPathComponent("Interview - Master." + ext)
        let missing = f.root.appendingPathComponent("Missing")
        let manager = FileManager.default
        try manager.createSymbolicLink(at: link, withDestinationURL: missing)
        try await f.settle(runner)
        let result = try XCTUnwrap(runner.queue.item(item.id))
        let url = try XCTUnwrap(runner.fileURL(for: result))
        XCTAssertEqual(url.lastPathComponent, "Interview - Master 2." + ext)
        XCTAssertEqual(try Data(contentsOf: url), Data("old".utf8))
        XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: link.path), missing.path)
        XCTAssertFalse(manager.fileExists(atPath: missing.path))
        XCTAssertEqual(f.launched.count, 1)
    }

    func testOtherWindowCannotCancelOrRemoveRetriedExportWithStaleActions() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let runner = f.runner(succeeding: true)
        runner.pause()
        let first = try runner.add(project: f.project, settings: .init(), title: "Master")
        let next = try runner.add(project: f.project, settings: .init(), title: "Second")
        let cancel = runner.action(for: first)
        runner.cancel(cancel)
        let done = runner.action(for: try XCTUnwrap(runner.queue.item(first.id)))
        runner.retry(done)
        runner.cancel(cancel)
        runner.remove(done)
        let retried = try XCTUnwrap(runner.queue.item(first.id))
        XCTAssertEqual(retried.status, .waiting)
        XCTAssertEqual(retried.batch, runner.queue.item(next.id)?.batch)
        // A history confirmation already open must not remove later results.
        runner.cancel(runner.action(for: next))
        let cancelled = runner.action(for: try XCTUnwrap(runner.queue.item(next.id)))
        runner.resume()
        try await f.settle(runner)
        runner.retry(done)
        runner.removeDone([done, cancelled])
        XCTAssertNil(runner.queue.item(next.id))
        let result = try XCTUnwrap(runner.queue.item(first.id))
        XCTAssertNotNil(runner.fileURL(for: result))
        XCTAssertEqual(f.launched.count, 1)
    }

    func testInPlaceChangeAfterPublicationCannotAuthorizeSharing() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let file = f.root.appendingPathComponent("stage.mov")
        let destination = f.root.appendingPathComponent("export.mov")
        try Data([1, 2, 3]).write(to: file)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let before = try XCTUnwrap(MediaFileIdentity.readOnWorker(handle))
        XCTAssertTrue(try ExportQueueRunner.publish(file, to: destination))
        XCTAssertNotNil(ExportQueueRunner.publishedIdentity(before, handle: handle, at: destination))
        let other = try FileHandle(forWritingTo: destination)
        try other.write(contentsOf: Data([4, 5, 6, 7]))
        try other.close()
        XCTAssertEqual(MediaFileIdentity.readOnWorker(handle), MediaFileIdentity.readOnWorker(destination))
        XCTAssertNil(ExportQueueRunner.publishedIdentity(before, handle: handle, at: destination))
        XCTAssertEqual(try Data(contentsOf: destination), Data([4, 5, 6, 7]))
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
