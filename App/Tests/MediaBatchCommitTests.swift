import EditorCore
import XCTest
@testable import Editor

final class MediaBatchCommitTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    @MainActor
    private func finish(_ model: EditorModel) {
        model.store.thumbnailer.cancel(model.rootProject.id)
        model.release()
        model.versionKeeper.flush()
    }

    private func sample(_ folder: String, frequency: Double) throws -> URL {
        let directory = root.appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("Mic.m4a")
        try SampleMedia.makeTone(at: url, seconds: 1, frequency: frequency)
        return url
    }

    @MainActor
    func testFilesBatchAfterBackgroundSaveIsReadableImmediatelyAndUndoesTogether() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let project = try store.create(name: "Cut")
        let model = EditorModel(project: project, store: store)
        defer { finish(model) }
        let a = try sample("A", frequency: 220)
        let b = try sample("B", frequency: 880)
        let missing = root.appendingPathComponent("Missing.m4a")
        // A delayed picker may finish after the scene's last save.
        model.close()
        await model.importFiles([a, missing, b])
        XCTAssertFalse(model.isImporting)
        XCTAssertTrue(model.message?.contains("2 of 3") == true)
        let reopened = try ProjectStore(root: store.root).open(project.id)
        XCTAssertEqual(reopened.media.map(\.name), ["Mic", "Mic"])
        XCTAssertEqual(Set(reopened.media.map(\.fileName)).count, 2)
        XCTAssertEqual(reopened.audioTracks.flatMap(\.clips).map(\.mediaID), reopened.media.map(\.id))
        for (item, url) in zip(reopened.media, [a, b]) {
            XCTAssertEqual(try Data(contentsOf: model.library.url(item)), try Data(contentsOf: url))
        }
        model.undo()
        XCTAssertTrue(model.rootProject.media.isEmpty)
        XCTAssertFalse(model.canUndo)
    }

    @MainActor
    func testBatchOnlyReportsUnchangedFilesAndNeverPublishesStaleTracks() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let project = try store.create(name: "Cut")
        let model = EditorModel(project: project, store: store)
        defer { finish(model) }
        let a = try await model.library.stageImport(at: sample("A", frequency: 220))
        let b = try await model.library.stageImport(at: sample("B", frequency: 880))
        let replacement = model.library.url(a.item)
        try Data([42]).write(to: replacement, options: .atomic)
        let accepted = await model.commitImports([a, b])
        XCTAssertEqual(accepted, [b.item.id])
        XCTAssertNil(model.library.entry(a.item.id))
        XCTAssertNotNil(model.library.entry(b.item.id))
        XCTAssertEqual(try Data(contentsOf: replacement), Data([42]))
        XCTAssertEqual(try ProjectStore(root: store.root).open(project.id).media.map(\.id), [b.item.id])
        XCTAssertTrue(model.message?.contains("1 of 2") == true)
    }

    @MainActor
    func testDeferredBatchWaitsForDragAndHonoursAnotherWindowSave() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let project = try store.create(name: "Cut")
        let model = EditorModel(project: project, store: store)
        defer { finish(model) }
        let item = try await model.library.stageImport(at: sample("A", frequency: 220))
        model.beginDrag()
        await model.commitImports([item])
        XCTAssertEqual(model.rootProject, project)
        var other = project
        other.name = "Other window"
        try store.save(other)
        model.cancelDrag()
        XCTAssertEqual(model.rootProject.media.map(\.id), [item.item.id])
        XCTAssertNotNil(model.saveConflict)
        XCTAssertEqual(try ProjectStore(root: store.root).open(project.id), other)
        XCTAssertTrue(model.canUndo)
    }

    @MainActor
    func testCancelledOrRetiredBatchReturnsNoIDsOrTracks() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let project = try store.create(name: "Cut")
        let model = EditorModel(project: project, store: store)
        defer { finish(model) }
        for retire in [false, true] {
            let item = try await model.library.stageImport(at: sample("A", frequency: 220))
            if retire { model.retire() }
            let ids = await Task { @MainActor in
                if !retire { withUnsafeCurrentTask { $0?.cancel() } }
                return await model.commitImports([item])
            }.value
            XCTAssertTrue(ids.isEmpty)
            XCTAssertNil(model.library.entry(item.item.id))
            XCTAssertFalse(FileManager.default.fileExists(atPath: model.library.url(item.item).path))
            XCTAssertEqual(try ProjectStore(root: store.root).open(project.id), project)
        }
        XCTAssertFalse(model.canUndo)
    }
}
