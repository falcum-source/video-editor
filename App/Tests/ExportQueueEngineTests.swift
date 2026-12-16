import AVFoundation
import EditorCore
import XCTest
@testable import Editor

/// The export queue on the demo project (1280 × 720, 9 s): saved and read back, run one at a time into its own
/// folder from a snapshot, without touching the project's file.
@MainActor
final class ExportQueueEngineTests: XCTestCase {
    nonisolated(unsafe) private var root = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("export-queue-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeRunner(_ store: ProjectStore) -> ExportQueueRunner {
        ExportQueueRunner(store: store, folder: root.appendingPathComponent("Queue", isDirectory: true),
                          outputFolder: root.appendingPathComponent("Exports", isDirectory: true))
    }

    private func makeStore() async throws -> (ProjectStore, Project) {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let project = try await SampleMedia.makeDemoProject(in: store)
        store.reload()
        return (store, project)
    }

    func testQueueIsSavedAndReadBack() async throws {
        let (store, project) = try await makeStore()
        let runner = makeRunner(store)
        runner.pause()
        let item = try runner.add(project: project, settings: PlatformPreset.discord10.settings, title: "Discord")
        XCTAssertEqual(runner.queue.items.map(\.id), [item.id])
        XCTAssertNil(runner.job, "paused: nothing starts")

        let again = makeRunner(store)
        again.startIfNeeded()
        XCTAssertEqual(again.queue.items.map(\.id), [item.id])
        XCTAssertTrue(again.queue.isPaused)
        XCTAssertEqual(again.queue.items.first?.snapshot, project)
        again.remove(item.id)
        XCTAssertTrue(again.queue.items.isEmpty)
    }

    func testRunsInOrderFromTheSnapshot() async throws {
        let (store, project) = try await makeStore()
        let projectFile = store.folder(project.id).appendingPathComponent("project.json")
        let before = try Data(contentsOf: projectFile)
        let runner = makeRunner(store)
        runner.pause()
        var short = ExportSettings(codec: .h264, resolution: .hd720, frameRate: .fps30)
        short.range = .range(TimeRange(start: .zero, duration: Time(seconds: 2)))
        let a = try runner.add(project: project, settings: short, title: "First")
        var targeted = short
        targeted.sizeTarget = .megabytes(1)
        let b = try runner.add(project: project, settings: targeted, title: "Second")
        runner.resume()

        let deadline = Date().addingTimeInterval(180)
        while runner.queue.hasPending, Date() < deadline { try await Task.sleep(nanoseconds: 200_000_000) }
        let items = runner.queue.items
        XCTAssertEqual(items.map(\.id), [a.id, b.id])
        for item in items {
            guard case .finished = item.status else { return XCTFail("\(item.title): \(item.status)") }
            let url = try XCTUnwrap(runner.fileURL(for: item))
            XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "Exports")
            let asset = AVURLAsset(url: url)
            let duration = try await asset.load(.duration)
            XCTAssertEqual(duration.seconds, 2, accuracy: 0.1)
        }
        XCTAssertEqual(runner.overallProgress, 1)
        // The 1 MB target holds (a second pass if the first came out larger).
        let second = try XCTUnwrap(runner.fileURL(for: items[1]))
        let bytes = try XCTUnwrap(second.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        XCTAssertLessThanOrEqual(bytes, 1_000_000)
        // The export-only model never saved its snapshot over the project.
        XCTAssertEqual(try Data(contentsOf: projectFile), before)
    }

    func testCancelAWaitingExport() async throws {
        let (store, project) = try await makeStore()
        let runner = makeRunner(store)
        runner.pause()
        let a = try runner.add(project: project, settings: ExportSettings(), title: "A")
        runner.cancel(a.id)
        XCTAssertEqual(runner.queue.item(a.id)?.status, .cancelled)
        runner.retry(a.id)
        runner.pause()
        runner.cancel(a.id)
        XCTAssertEqual(runner.queue.item(a.id)?.status, .cancelled)
        runner.removeDone()
        XCTAssertTrue(runner.queue.items.isEmpty)
    }
}

extension ExportQueueEngineTests {
    func testRecoveryDoesNotRemoveThePreviousPublishedExportOnRetry() async throws {
        let (store, project) = try await makeStore()
        let runner = makeRunner(store)
        let item = try ExportQueueItem(project: project, settings: ExportSettings(), title: "Original")
        var saved = ExportQueue(items: [item], isPaused: true)
        saved.start(item.id)
        saved.setOutputName(item.id, "Original.mp4")
        saved.finish(item.id, fileName: "Original.mp4")
        saved.retry(item.id)
        saved.start(item.id)
        let files = FileManager.default
        try files.createDirectory(at: runner.outputFolder, withIntermediateDirectories: true)
        let published = runner.outputFolder.appendingPathComponent("Original.mp4")
        let bytes = Data("previous export".utf8)
        try bytes.write(to: published)
        let work = runner.folder.appendingPathComponent("Rendering")
        try files.createDirectory(at: work, withIntermediateDirectories: true)
        let partial = work.appendingPathComponent(item.id.uuidString)
            .appendingPathExtension(item.settings.effectiveFileType.fileExtension)
        try Data("unfinished".utf8).write(to: partial)
        try ExportQueue.encode(saved).write(to: runner.folder.appendingPathComponent("queue.json"))
        runner.pause() // The queue may not have been loaded by the screen yet.
        XCTAssertEqual(runner.queue.item(item.id)?.status, .waiting)
        XCTAssertEqual(try Data(contentsOf: published), bytes)
        XCTAssertFalse(files.fileExists(atPath: partial.path))
        runner.remove(item.id, deleteFile: true)
        XCTAssertEqual(try Data(contentsOf: published), bytes)
    }

    func testUnreadableQueueIsPreserved() async throws {
        let (store, project) = try await makeStore()
        let runner = makeRunner(store)
        try FileManager.default.createDirectory(at: runner.folder, withIntermediateDirectories: true)
        let file = runner.folder.appendingPathComponent("queue.json")
        let unknown = Data("{\"format\":999}".utf8)
        try unknown.write(to: file)
        runner.startIfNeeded()
        XCTAssertNotNil(runner.persistenceWarning)
        XCTAssertThrowsError(try runner.add(project: project, settings: ExportSettings(), title: "New"))
        XCTAssertEqual(try Data(contentsOf: file), unknown)
    }
}

extension ExportQueueEngineTests {
    func testPartialExportIncludesBothTransitionHandlesOnlyInsidePlayedWindow() async throws {
        let (store, project) = try await makeStore()
        let model = EditorModel(project: project, store: store, exportOnly: true)
        defer { model.release() }
        await model.open()
        var edit = project
        let video = try XCTUnwrap(edit.tracks.firstIndex { $0.kind == .video && $0.clips.count >= 2 })
        let incoming = edit.tracks[video].clips[1]
        try edit.setTransition(incoming.id, Transition())
        let window = try XCTUnwrap(edit.playedTransitions(trackIndex: video).first).window
        let frame = edit.settings.frameRate.frame
        func validatePicture(_ time: Time) throws {
            try model.validateExportSources(edit, range: TimeRange(start: time, duration: frame), video: true, audio: false)
        }

        // The incoming reverse copy is unavailable before the cut, even with its original open.
        try validatePicture(incoming.start - frame)
        edit.tracks[video].clips[1].reversed = true
        XCTAssertThrowsError(try validatePicture(incoming.start - frame))
        XCTAssertNoThrow(try validatePicture(window.start - frame))
        edit.tracks[video].clips[1].reversed = false
        let outgoing = edit.tracks[video].clips[0]
        let index = try XCTUnwrap(edit.media.firstIndex { $0.id == outgoing.mediaID })
        edit.media[index].fileName = "offline.mov"
        XCTAssertThrowsError(try validatePicture(incoming.start))
        XCTAssertNoThrow(try validatePicture(window.end))

        // The audio mix also draws on the incoming handle before the cut.
        let audio = try XCTUnwrap(edit.tracks.firstIndex { $0.kind == .audio && !$0.clips.isEmpty })
        let tone = edit.tracks[audio].clips[0].mediaID
        let missing = MediaItem(name: "Mic", kind: .audio, fileName: "missing.wav", duration: Time(seconds: 9), hasAudio: true)
        edit.media.append(missing)
        edit.tracks[audio].clips = [
            Clip(mediaID: tone, start: .zero, duration: incoming.start),
            Clip(mediaID: missing.id, start: incoming.start, duration: Time(seconds: 3),
                 sourceStart: Time(seconds: 1), transitionIn: Transition())
        ]
        let before = TimeRange(start: incoming.start - frame, duration: frame)
        XCTAssertThrowsError(try model.validateExportSources(edit, range: before, video: false, audio: true))
        let bus = edit.addSubmix()
        try edit.setSubmixSolo(bus.id, true)
        XCTAssertNoThrow(try model.validateExportSources(edit, range: before, video: false, audio: true))
        _ = try edit.addSend(from: edit.tracks[audio].id, to: bus.id)
        XCTAssertThrowsError(try model.validateExportSources(edit, range: before, video: false, audio: true))
        edit.tracks[audio].clips[1].muted = true
        XCTAssertNoThrow(try model.validateExportSources(edit, range: before, video: false, audio: true))
        edit.tracks[audio].clips[1].muted = false
        edit.tracks[audio].clips[1].sourceStart = .zero
        XCTAssertNoThrow(try model.validateExportSources(edit, range: before, video: false, audio: true))
    }

    func testMissingOriginalFailsOnlyWhenUsedByTheRequestedRange() async throws {
        let (store, project) = try await makeStore()
        let model = EditorModel(project: project, store: store, exportOnly: true)
        await model.open()
        defer { model.release() }
        var snapshot = project
        let track = try XCTUnwrap(snapshot.videoTracks.first)
        let first = try XCTUnwrap(track.clips.first)
        let last = try XCTUnwrap(track.clips.last)
        let index = try XCTUnwrap(snapshot.media.firstIndex { $0.id == first.mediaID })
        snapshot.media[index].fileName = "missing-\(UUID().uuidString).mov"
        XCTAssertThrowsError(try model.validateExportSources(snapshot, range: first.range, video: true, audio: false))
        XCTAssertNoThrow(try model.validateExportSources(snapshot, range: last.range, video: true, audio: false))
        XCTAssertNoThrow(try model.validateExportSources(snapshot, range: first.range, video: false, audio: true))
        try snapshot.setClipEnabled(first.id, to: false)
        XCTAssertNoThrow(try model.validateExportSources(snapshot, range: first.range, video: true, audio: true))
        try snapshot.setClipEnabled(first.id, to: true)
        // A readable replacement without the matching track loaded must fail too.
        snapshot.media[index].fileName = try XCTUnwrap(project.mediaItem(last.mediaID)).fileName
        XCTAssertThrowsError(try model.validateExportSources(snapshot, range: first.range, video: true, audio: false))
        XCTAssertNoThrow(try model.validateExportSources(project, range: first.range, video: true, audio: false))
    }
}

extension ExportQueueEngineTests {
    func testBlockedExportsFolderPreservesBatchAcrossLaunchUntilResumed() async throws {
        let (store, project) = try await makeStore()
        let runner = makeRunner(store)
        let obstacle = root.appendingPathComponent("Exports", isDirectory: false)
        let original = Data("a user file".utf8)
        try original.write(to: obstacle)
        runner.pause()
        let first = try runner.add(project: project, settings: ExportSettings(), title: "First")
        let second = try runner.add(project: project, settings: ExportSettings(), title: "Second")
        runner.resume()
        XCTAssertTrue(runner.queue.isPaused)
        XCTAssertNil(runner.job)
        XCTAssertNotNil(runner.destinationWarning)
        XCTAssertEqual(runner.queue.waiting.map(\.id), [first.id, second.id])
        XCTAssertEqual(runner.queue.items.map(\.attempts), [0, 0])

        let again = makeRunner(store)
        again.startIfNeeded()
        XCTAssertTrue(again.queue.isPaused)
        XCTAssertNotNil(again.destinationWarning)
        XCTAssertEqual(try Data(contentsOf: obstacle), original)
        try FileManager.default.moveItem(at: obstacle, to: root.appendingPathComponent("Moved"))
        again.resume()
        XCTAssertNil(again.destinationWarning)
        XCTAssertEqual(again.queue.running?.id, first.id)
        XCTAssertEqual(again.queue.waiting.map(\.id), [second.id])
        XCTAssertTrue(try again.outputFolder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
        again.cancel(second.id)
        again.cancel(first.id)
        let deadline = Date().addingTimeInterval(30)
        while again.job != nil, Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertNil(again.job)
    }

    func testRelaunchSkipsDeletedProjectAndMissingMediaThenFinishesNextJob() async throws {
        let (store, project) = try await makeStore()
        let runner = makeRunner(store)
        var short = ExportSettings(codec: .h264, resolution: .hd720, frameRate: .fps30)
        short.range = .range(TimeRange(start: .zero, duration: Time(seconds: 0.5)))
        var deleted = try ExportQueueItem(project: project, settings: short, title: "Deleted", keepSnapshot: false)
        deleted.projectID = UUID()
        var missing = project
        let first = try XCTUnwrap(missing.videoTracks.first?.clips.first)
        let index = try XCTUnwrap(missing.media.firstIndex { $0.id == first.mediaID })
        missing.media[index].fileName = "offline.mov"
        let offline = try ExportQueueItem(project: missing, settings: short, title: "Missing media")
        let good = try ExportQueueItem(project: project, settings: short, title: "Available")
        var saved = ExportQueue(items: [deleted, offline, good])
        saved.start(deleted.id)
        try FileManager.default.createDirectory(at: runner.folder, withIntermediateDirectories: true)
        try ExportQueue.encode(saved).write(to: runner.folder.appendingPathComponent("queue.json"))
        runner.startIfNeeded()
        let deadline = Date().addingTimeInterval(90)
        while runner.queue.hasPending, Date() < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        let items = runner.queue.items
        XCTAssertEqual(items.map(\.id), [deleted.id, offline.id, good.id])
        guard items.count == 3, case .failed = items[0].status, case .failed = items[1].status,
              case .finished = items[2].status else { return XCTFail("Unexpected states: \(items.map(\.status))") }
        XCTAssertEqual(items.map(\.attempts), [2, 1, 1])
        XCTAssertNotNil(runner.fileURL(for: items[2]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: runner.outputFolder.path).count, 1)
    }
}
