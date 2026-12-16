import EditorCore
import Foundation
import XCTest
@testable import Editor

/// Temporary file contents are sentinels. The queue stays paused throughout.
@MainActor
final class QueuedMediaTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var queueFolder: URL { root.appendingPathComponent("Queue") }
    private func runner(_ store: ProjectStore) -> ExportQueueRunner {
        ExportQueueRunner(store: store, folder: queueFolder, outputFolder: root.appendingPathComponent("Exports"))
    }

    private func recording(_ store: ProjectStore) throws -> Project {
        var project = try store.create(name: "Recording")
        let item = MediaItem(name: "Match", kind: .video, fileName: "previous.mov",
                             duration: Time(seconds: 2), width: 320, height: 180, frameRate: .fps30)
        project.media = [item]
        try project.append(media: item.id, toTrack: project.tracks[0].id)
        try store.save(project)
        for name in ["previous.mov", "current.mov"] {
            try Data(name.utf8).write(to: store.mediaFolder(project.id).appendingPathComponent(name))
        }
        return project
    }

    private func verified(in folder: URL) throws -> OptimizedMedia {
        let source = try XCTUnwrap(MediaFileIdentity.readOnWorker(folder.appendingPathComponent("previous.mov")))
        let copy = try XCTUnwrap(MediaFileIdentity.readOnWorker(folder.appendingPathComponent("current.mov")))
        return OptimizedMedia(original: "previous.mov", sourceRevision: source, fileName: "current.mov",
                              revision: copy, rate: .fps30, streams: [])
    }

    func testDeclinedOptimizationDiscardsOnlyItsOwnFile() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let project = try recording(store)
        let folder = store.mediaFolder(project.id)
        let made = try verified(in: folder)
        XCTAssertTrue(made.unchanged(in: folder))
        let source = folder.appendingPathComponent(made.original)
        let copy = folder.appendingPathComponent(made.fileName)
        try Data("relinked".utf8).write(to: source, options: .atomic)
        XCTAssertFalse(made.unchanged(in: folder))
        let second = try verified(in: folder)
        try Data("new recording".utf8).write(to: copy, options: .atomic)
        XCTAssertFalse(second.unchanged(in: folder))
        second.discard(in: folder)
        XCTAssertEqual(try Data(contentsOf: copy), Data("new recording".utf8))
        let third = try verified(in: folder)
        third.discard(in: folder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertEqual(try Data(contentsOf: source), Data("relinked".utf8))
    }

    private func replace(_ project: Project, in store: ProjectStore) throws -> Project {
        var next = project
        next.media[0].fileName = "current.mov"
        try store.save(next)
        let editor = EditorModel(project: next, store: store)
        editor.mediaManager.replaced(try verified(in: store.mediaFolder(next.id)), of: next.media[0].id)
        editor.release()
        return next
    }

    func testPausedSnapshotsSurviveEditorCleanupAndRelaunchUntilLastCancellation() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let original = try recording(store)
        let folder = store.mediaFolder(original.id)
        let old = folder.appendingPathComponent("previous.mov")
        let queue = runner(store)
        queue.pause()
        let a = try queue.add(project: original, settings: ExportSettings(), title: "One")
        let b = try queue.add(project: original, settings: ExportSettings(), title: "Two")
        let updated = try replace(original, in: store)
        XCTAssertEqual(try Data(contentsOf: old), Data("previous.mov".utf8))

        // A new store cannot depend on any of the old store's in-memory holds.
        let reopened = ProjectStore(root: store.root)
        let again = runner(reopened)
        again.startIfNeeded()
        XCTAssertTrue(again.queue.isPaused)
        XCTAssertEqual(again.queue.item(b.id)?.snapshot?.media, original.media)
        again.cancel(a.id)
        EditorModel(project: updated, store: reopened).release()
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))

        // An unrelated project's pending export with the same basename must not pin this file.
        let other = try recording(reopened)
        try again.add(project: other, settings: ExportSettings(), title: "Other")
        again.cancel(b.id)
        EditorModel(project: updated, store: reopened).release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("current.mov")), Data("current.mov".utf8))
    }

    func testExportOnlyTeardownNeverConsumesAnotherEditorsPendingRemoval() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let project = try recording(store)
        let live = EditorModel(project: project, store: store)
        live.mediaManager.replaced(try verified(in: store.mediaFolder(project.id)), of: project.media[0].id)
        let pending = store.folder(project.id).appendingPathComponent("removed-media.json")
        let before = try Data(contentsOf: pending)
        var reader: EditorModel? = EditorModel(project: project, store: store, exportOnly: true)
        reader?.release()
        reader = nil
        XCTAssertEqual(try Data(contentsOf: pending), before)

        // An independent editor closing cannot invalidate this window's undo.
        let updated = try replace(project, in: store)
        let media = store.mediaFolder(project.id)
        XCTAssertEqual(try Data(contentsOf: media.appendingPathComponent("previous.mov")), Data("previous.mov".utf8))
        XCTAssertEqual(try Data(contentsOf: media.appendingPathComponent("current.mov")), Data("current.mov".utf8))
        live.release()
        // Stale teardown must not delete the other editor's saved current.mov.
        XCTAssertTrue(FileManager.default.fileExists(atPath: media.appendingPathComponent(updated.media[0].fileName).path))
    }

    func testFailedQueueWriteAndUnreadableRelaunchDeferDestructiveCleanup() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let project = try recording(store)
        let queue = runner(store)
        queue.pause()
        let json = queueFolder.appendingPathComponent("queue.json")
        try FileManager.default.removeItem(at: json)
        try FileManager.default.createDirectory(at: json, withIntermediateDirectories: false)
        try queue.add(project: project, settings: ExportSettings(), title: "Pending")
        XCTAssertNotNil(queue.persistenceWarning)
        let updated = try replace(project, in: store)
        let old = store.mediaFolder(project.id).appendingPathComponent("previous.mov")
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
        try FileManager.default.removeItem(at: json)
        try Data("unreadable".utf8).write(to: json)
        let reopened = ProjectStore(root: store.root)
        let again = runner(reopened)
        again.startIfNeeded()
        XCTAssertNotNil(again.persistenceWarning)
        EditorModel(project: updated, store: reopened).release()
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
    }

    func testOptimizationCleanupPreservesEitherSideIfTheSavedFileIsUnavailable() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        for undo in [false, true] {
            for failure in ["evicted", "truncated", "replaced", "changedUnused"] {
                var project = try recording(store)
                let folder = store.mediaFolder(project.id)
                let active = undo ? "previous.mov" : "current.mov"
                let unused = undo ? "current.mov" : "previous.mov"
                project.media[0].fileName = active
                try store.save(project)
                let editor = EditorModel(project: project, store: store)
                editor.mediaManager.replaced(try verified(in: store.mediaFolder(project.id)), of: project.media[0].id)
                let selected = folder.appendingPathComponent(active)
                let other = folder.appendingPathComponent(unused)
                let replacement = Data("new footage".utf8)
                switch failure {
                case "evicted": try FileManager.default.removeItem(at: selected)
                case "truncated": try Data().write(to: selected)
                case "replaced": try replacement.write(to: selected, options: .atomic)
                default: try replacement.write(to: other, options: .atomic)
                }
                editor.release()
                let reopened = ProjectStore(root: store.root)
                EditorModel(project: try reopened.open(project.id), store: reopened).release()
                XCTAssertEqual(try Data(contentsOf: other), failure == "changedUnused" ? replacement : Data(unused.utf8))
            }
        }
    }

    func testOptimizationRetainsVersionAndRendererSourcesUntilReleased() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let original = try recording(store)
        let folder = store.folder(original.id).appendingPathComponent(VersionIndex.folderName)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let version = folder.appendingPathComponent(UUID().uuidString + ".json")
        try ProjectFile.encode(original).write(to: version)
        let updated = try replace(original, in: store)
        let old = store.mediaFolder(original.id).appendingPathComponent("previous.mov")
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
        try FileManager.default.removeItem(at: version)
        store.exportSources.saved(ExportQueue(), rendering: original)
        EditorModel(project: updated, store: store).release()
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
        store.exportSources.saved(ExportQueue(), rendering: nil)
        EditorModel(project: updated, store: store).release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
    }

    func testLegacyAndReplacedRemovalTargetsAreNeverDeleted() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let project = try recording(store)
        let target = store.mediaFolder(project.id).appendingPathComponent("current.mov")
        let pending = store.folder(project.id).appendingPathComponent("removed-media.json")
        let id = UUID()
        try JSONEncoder().encode(["current.mov": id]).write(to: pending)
        EditorModel(project: project, store: store).release()
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        let editor = EditorModel(project: project, store: store)
        editor.mediaManager.markForRemoval([("current.mov", id)])
        let bytes = Data("new camera".utf8)
        try bytes.write(to: target, options: .atomic)
        editor.release()
        XCTAssertEqual(try Data(contentsOf: target), bytes)
    }

    func testRemovalListCannotDeleteDirectoriesOrFilesOutsideMedia() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let project = try recording(store)
        let folder = store.mediaFolder(project.id)
        let nested = folder.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        let child = nested.appendingPathComponent("other.mov")
        try Data([1]).write(to: child)
        let editor = EditorModel(project: project, store: store)
        editor.mediaManager.markForRemoval(["../project.json", "folder", "folder/other.mov", "PREVIOUS.MOV"].map { ($0, UUID()) })
        editor.release()
        XCTAssertEqual(try Data(contentsOf: child), Data([1]))
        XCTAssertEqual(try store.open(project.id).media, project.media)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("previous.mov").path))
    }
}
