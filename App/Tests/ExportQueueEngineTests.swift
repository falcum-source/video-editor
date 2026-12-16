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
        // A readable replacement without the matching track loaded must fail too.
        snapshot.media[index].fileName = try XCTUnwrap(project.mediaItem(last.mediaID)).fileName
        XCTAssertThrowsError(try model.validateExportSources(snapshot, range: first.range, video: true, audio: false))
        XCTAssertNoThrow(try model.validateExportSources(project, range: first.range, video: true, audio: false))
    }
}
