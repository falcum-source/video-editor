import EditorCore
import XCTest
@testable import Editor

final class ProjectDeletionTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private func session(_ store: ProjectStore) -> AppSession {
        let key = UUID().uuidString
        let defaults = UserDefaults(suiteName: key)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: key) }
        return AppSession(store: store, defaults: defaults)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    @MainActor
    func testOtherWindowCannotDeleteAnOpenProjectOrItsUndoMedia() async throws {
        let store = ProjectStore(root: root)
        let editing = session(store)
        let gallery = session(store)
        let model = try editing.newProject(name: "Edited")
        let id = model.project.id
        let file = store.mediaFolder(id).appendingPathComponent("uncommitted.m4a")
        try Data([1, 2]).write(to: file)
        model.renameProject("Pending edit")
        XCTAssertTrue(model.canUndo)
        XCTAssertFalse(gallery.deleteProject(id))
        XCTAssertEqual(try Data(contentsOf: file), Data([1, 2]))
        model.undo()
        XCTAssertTrue(editing.closeProject())
        XCTAssertTrue(gallery.deleteProject(id))
    }

    @MainActor
    func testStaleSummaryCannotDeleteNewerFormat() async throws {
        let store = ProjectStore(root: root)
        let gallery = session(store)
        let project = try store.create(name: "Newer")
        let file = store.folder(project.id).appendingPathComponent("project.json")
        let newer = Data("{\"format\":\(Project.currentFormat + 1)}".utf8)
        try newer.write(to: file, options: .atomic)
        XCTAssertFalse(gallery.deleteProject(project.id))
        XCTAssertEqual(try Data(contentsOf: file), newer)
    }

    @MainActor
    func testDeletePromptExpiresOnOpenAndCannotFollowARevisionChange() async throws {
        let store = ProjectStore(root: root)
        let gallery = session(store)
        let project = try store.create(name: "Review")
        let review = try gallery.reviewDeletion(project.id, name: project.name)
        let editing = session(store)
        let model = try editing.openProject(project.id)
        XCTAssertThrowsError(try gallery.deleteProject(review))
        model.renameProject("Longer title")
        XCTAssertTrue(editing.closeProject())
        // Restore the original name. That does not restore the reviewed revision.
        try store.rename(project.id, to: project.name)
        XCTAssertThrowsError(try gallery.deleteProject(review))
        XCTAssertEqual(try store.open(project.id).name, project.name)
        let updated = try gallery.reviewDeletion(project.id, name: project.name)
        try gallery.deleteProject(updated)
        XCTAssertFalse(store.contains(project.id))
    }

    @MainActor
    func testDamageRequiresItsOwnConfirmationAndAStableFile() async throws {
        let store = ProjectStore(root: root)
        let gallery = session(store)
        let project = try store.create(name: "Damaged")
        let folder = store.folder(project.id)
        let file = folder.appendingPathComponent("project.json")
        try Data("{".utf8).write(to: file, options: .atomic)
        XCTAssertFalse(gallery.deleteProject(project.id))
        try FileManager.default.removeItem(at: folder.appendingPathComponent("summary.json"))
        store.reload()
        XCTAssertFalse(store.contains(project.id))
        let review = try gallery.reviewDeletion(project.id, name: project.name)
        XCTAssertTrue(review.damaged)
        XCTAssertThrowsError(try gallery.deleteProject(review))
        try Data("[".utf8).write(to: file, options: .atomic)
        XCTAssertThrowsError(try gallery.deleteProject(review, confirmDamage: true))
        XCTAssertEqual(try Data(contentsOf: file), Data("[".utf8))
        let replacement = try gallery.reviewDeletion(project.id, name: project.name)
        try gallery.deleteProject(replacement, confirmDamage: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    @MainActor
    func testUnfinishedVoiceOverBlocksDeletionEvenAfterPrompt() async throws {
        let store = ProjectStore(root: root)
        let gallery = session(store)
        let project = try store.create(name: "Take")
        let review = try gallery.reviewDeletion(project.id, name: project.name)
        let recorder = VoiceOverRecovery(project: project.id, media: store.mediaFolder(project.id), storage: root)
        let id = UUID()
        let file = recorder.recording(id)
        try Data([2, 3]).write(to: file)
        recorder.began(id)
        defer { recorder.release(id) }
        XCTAssertThrowsError(try gallery.deleteProject(review))
        XCTAssertEqual(try Data(contentsOf: file), Data([2, 3]))
        XCTAssertTrue(store.contains(project.id))
    }

    @MainActor
    func testRetiredEditorDoesNotBlockOwnerAfterImmediateReopen() async throws {
        let store = ProjectStore(root: root)
        let editing = session(store)
        let first = try editing.newProject(name: "First")
        let id = first.project.id
        XCTAssertTrue(editing.closeProject())
        let reopened = try editing.openProject(id)
        XCTAssertFalse(first === reopened)
        try editing.renameProject(id, to: "Second")
        XCTAssertTrue(editing.deleteProject(id))
        XCTAssertNil(editing.current)
        XCTAssertNil(editing.lastProjectID)
    }

    @MainActor
    func testQueueProtectsPausedAndRenderingProjectsUntilTheLastReaderFinishes() async throws {
        let store = ProjectStore(root: root)
        let gallery = session(store)
        let project = try store.create(name: "Movie")
        let review = try gallery.reviewDeletion(project.id, name: project.name)
        let item = ExportQueueItem(projectID: project.id, projectName: project.name, title: "Legacy",
                                   settings: ExportSettings(), duration: Time(seconds: 3))
        var queue = ExportQueue(items: [item], isPaused: true)
        store.exportSources.saved(queue, rendering: nil)
        XCTAssertThrowsError(try gallery.deleteProject(review))
        XCTAssertFalse(gallery.deleteProject(project.id))
        let unrelated = try store.create(name: "Other")
        XCTAssertTrue(gallery.deleteProject(unrelated.id))

        queue.cancel(item.id)
        store.exportSources.saved(queue, rendering: project)
        XCTAssertThrowsError(try gallery.reviewDeletion(project.id, name: project.name))
        store.exportSources.saved(queue, rendering: nil)
        try gallery.deleteProject(review)
        XCTAssertFalse(store.contains(project.id))
    }

    @MainActor
    func testFailedQueueWritesProtectBothVersionsUntilRetrySaveSucceeds() async throws {
        let store = ProjectStore(root: root)
        let gallery = session(store)
        let saved = try store.create(name: "Saved")
        let live = try store.create(name: "Waiting")
        func item(_ project: Project) -> ExportQueueItem {
            ExportQueueItem(projectID: project.id, projectName: project.name, title: "Master",
                            settings: ExportSettings(), snapshot: project, duration: Time(seconds: 2))
        }
        let older = item(saved), newer = item(live)
        store.exportSources.saved(ExportQueue(items: [older]), rendering: nil)
        var current = ExportQueue(items: [newer])
        store.exportSources.deferCleanup(queue: current)
        XCTAssertFalse(gallery.deleteProject(saved.id))
        XCTAssertFalse(gallery.deleteProject(live.id))
        current.cancel(newer.id)
        store.exportSources.saved(current, rendering: nil)
        XCTAssertTrue(gallery.deleteProject(saved.id))
        XCTAssertTrue(gallery.deleteProject(live.id))
    }

    @MainActor
    func testFinishedAndFailedHistoryDoesNotBlockCleanupOrLoseExports() async throws {
        let store = ProjectStore(root: root)
        let gallery = session(store)
        let project = try store.create(name: "Master")
        let output = root.appendingPathComponent("Rendered.mov")
        try Data([3, 4]).write(to: output)
        let items = [ExportQueueStatus.finished(fileName: output.lastPathComponent), .failed("No space")].map { status in
            var item = ExportQueueItem(projectID: project.id, projectName: project.name, title: "Video",
                                       settings: ExportSettings(), snapshot: project, duration: Time(seconds: 2))
            item.status = status
            return item
        }
        store.exportSources.saved(ExportQueue(items: items), rendering: nil)
        XCTAssertTrue(gallery.deleteProject(project.id))
        XCTAssertEqual(try Data(contentsOf: output), Data([3, 4]))
    }
}
