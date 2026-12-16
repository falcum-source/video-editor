import EditorCore
import XCTest
@testable import Editor

final class ProjectExitTests: XCTestCase {
    private func store() -> ProjectStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return ProjectStore(root: root)
    }

    private func session(_ store: ProjectStore) -> AppSession {
        let key = UUID().uuidString
        let defaults = UserDefaults(suiteName: key)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: key) }
        return AppSession(store: store, defaults: defaults)
    }

    @MainActor
    func testUntouchedWindowAndRetiredEditorNeverRewriteNewerWork() throws {
        let store = store()
        let first = session(store), second = session(store)
        let model = try first.newProject(name: "Before")
        let other = try second.openProject(model.project.id)
        other.renameProject("After")
        second.appDidEnterBackground()
        first.appDidEnterBackground()
        XCTAssertTrue(first.closeProject())
        XCTAssertNil(model.saveConflict)
        XCTAssertTrue(model.retired)
        model.amendWithoutUndo { $0.name = "Late metadata" }
        XCTAssertFalse(model.saveNow())
        XCTAssertEqual(try store.open(model.project.id).name, "After")
        XCTAssertTrue(second.closeProject())
    }

    @MainActor
    func testCompetingEditsKeepUndoAndCopyLocalTimelineAndMedia() async throws {
        let store = store()
        var project = try store.create(name: "Interview")
        let file = "voice.m4a"
        let audio = MediaItem(name: "Voice", kind: .audio, fileName: file, duration: Time(seconds: 2), hasAudio: true)
        project.media.append(audio)
        let bytes = Data([1, 3, 5])
        try bytes.write(to: store.mediaFolder(project.id).appendingPathComponent(file))
        try store.save(project)
        let session = session(store)
        let model = try session.openProject(project.id)
        model.renameProject("My cut")
        try store.rename(project.id, to: "Other cut")
        XCTAssertFalse(session.closeProject())
        XCTAssertTrue(session.current === model)
        XCTAssertTrue(model.canUndo)
        XCTAssertEqual(model.saveConflict, .changed)
        XCTAssertThrowsError(try session.newProject(name: "Unexpected"))
        XCTAssertEqual(store.summaries.count, 1)
        let id = try await session.saveCopyAndClose(model)
        XCTAssertNil(session.current)
        XCTAssertEqual(try store.open(project.id).name, "Other cut")
        XCTAssertEqual(try store.open(id).name, "My cut copy")
        XCTAssertEqual(try Data(contentsOf: store.mediaFolder(id).appendingPathComponent(file)), bytes)
    }

    @MainActor
    func testDeletedProjectCanBeLeftOrRecoveredWithMediaOffline() async throws {
        let store = store()
        let session = session(store)
        let clean = try session.newProject(name: "Clean")
        XCTAssertTrue(store.delete(clean.project.id))
        XCTAssertTrue(session.closeProject())
        var project = try store.create(name: "Deleted")
        project.media.append(MediaItem(name: "Unavailable", kind: .audio, fileName: "lost.m4a",
                                       duration: Time(seconds: 1), hasAudio: true))
        try store.save(project)
        let model = try session.openProject(project.id)
        model.renameProject("My timeline")
        XCTAssertTrue(store.delete(project.id))
        XCTAssertFalse(session.closeProject())
        XCTAssertEqual(model.saveConflict, .removed)
        let id = try await session.saveCopyAndClose(model)
        XCTAssertFalse(store.contains(project.id))
        XCTAssertEqual(try store.open(id).media.first?.fileName, "")
    }

    @MainActor
    func testPendingWorkAndFailedCopyLeaveTheEditorOpen() async throws {
        let store = store()
        let session = session(store)
        var project = try store.create(name: "Saved")
        project.media.append(MediaItem(name: "Unreadable", kind: .audio, fileName: "blocked",
                                       duration: Time(seconds: 1), hasAudio: true))
        try store.save(project)
        let badFile = store.mediaFolder(project.id).appendingPathComponent("blocked")
        try FileManager.default.createDirectory(at: badFile, withIntermediateDirectories: true)
        let model = try session.openProject(project.id)
        model.imports += 1
        XCTAssertFalse(session.closeProject())
        model.imports -= 1
        model.pendingVoiceOvers += 1
        XCTAssertFalse(session.closeProject())
        model.pendingVoiceOvers -= 1
        model.renameProject("Unsaved")
        try store.rename(project.id, to: "Latest")
        XCTAssertFalse(session.closeProject())
        do {
            try await session.saveCopyAndClose(model)
            XCTFail("A directory is not a recording")
        } catch {}
        XCTAssertTrue(session.current === model)
        XCTAssertTrue(model.canUndo)
        XCTAssertEqual(store.summaries.count, 1)
        XCTAssertEqual(try store.open(project.id).name, "Latest")
        model.undo()
        XCTAssertTrue(session.closeProject())
        XCTAssertEqual(try store.open(project.id).name, "Latest")
    }
}
