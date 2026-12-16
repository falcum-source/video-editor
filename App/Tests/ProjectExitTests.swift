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
    func testExternalRevisionWithSameByteCountAndDateCannotBeOverwritten() async throws {
        let store = store()
        let first = session(store)
        let model = try first.newProject(name: "Original")
        let id = model.project.id
        let file = store.folder(id).appendingPathComponent("project.json")
        let original = try FileManager.default.attributesOfItem(atPath: file.path)
        model.renameProject("Local timeline")

        // A restore through Files, outside this store's cache. Don't reload
        // the project browser before the waiting autosave gets a chance to run.
        let replacement = ProjectStore(root: store.root)
        try replacement.rename(id, to: "Restored")
        try FileManager.default.setAttributes([.modificationDate: try XCTUnwrap(original[.modificationDate])],
                                              ofItemAtPath: file.path)
        let changed = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(original[.size] as? NSNumber, changed[.size] as? NSNumber)
        first.appDidEnterBackground()
        XCTAssertEqual(model.saveConflict, .changed)
        XCTAssertEqual(try replacement.open(id).name, "Restored")
        XCTAssertFalse(first.closeProject())
        guard first.current === model else { return XCTFail("Lost unsaved edits") }
        let copy = try await first.saveCopyAndClose(model)
        XCTAssertEqual(try store.open(copy).name, "Local timeline copy")
        XCTAssertEqual(try store.open(id).name, "Restored")
    }

    @MainActor
    func testExternalRemovalOrPartialFileIsNotOverwrittenOnAutosave() async throws {
        let store = store()
        let first = session(store)
        let model = try first.newProject(name: "Saved")
        let file = store.folder(model.project.id).appendingPathComponent("project.json")
        let data = try Data(contentsOf: file)
        model.renameProject("Still editing")
        try FileManager.default.removeItem(at: file)
        XCTAssertFalse(model.saveNow())
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try data.prefix(4).write(to: file)
        XCTAssertFalse(model.saveNow())
        XCTAssertEqual(try Data(contentsOf: file), data.prefix(4))
        XCTAssertTrue(model.canUndo)
        try data.write(to: file, options: .atomic)
        XCTAssertTrue(first.closeProject())
        XCTAssertEqual(try store.open(model.project.id).name, "Still editing")
    }

    @MainActor
    func testRelinkSheetCannotReopenOldSnapshotOrSwitchWordsBack() async throws {
        let store = store()
        var project = try store.create(name: "Interview")
        let mic = MediaItem(name: "Mic", kind: .audio, fileName: "one.m4a", duration: Time(seconds: 1))
        project.media = [mic]
        try store.save(project)
        let selected = try store.open(project.id)
        let folder = store.folder(project.id).appendingPathComponent("Transcripts")
        let transcripts = TranscriptStore(folder: folder, media: project.media)
        try transcripts.save(Transcript(mediaID: mic.id, locale: "en", words: [], speakers: ["First"]))
        try transcripts.archiveForRelink(mic.id, from: mic.fileName, restoring: "two.m4a")
        project.media[0].fileName = "two.m4a"
        try store.save(project)
        let current = Transcript(mediaID: mic.id, locale: "en", words: [], speakers: ["Second"])
        try transcripts.saveDetected([mic.id: current], streams: [mic.id: [1]], chosen: [mic.id])

        XCTAssertThrowsError(try EditorModel(opening: selected, store: store))
        let actual = TranscriptStore(folder: folder)
        XCTAssertEqual(actual.transcript(mic.id), current)
        XCTAssertEqual(actual.confirmedMicrophones[mic.id], [1])
        let editor = try EditorModel(opening: store.open(project.id), store: store)
        editor.renameProject("New cut")
        XCTAssertTrue(editor.saveNow())
        editor.release()
        XCTAssertEqual(try store.open(project.id).name, "New cut")
        XCTAssertTrue(store.delete(project.id))
        XCTAssertThrowsError(try EditorModel(opening: project, store: store))
        XCTAssertFalse(store.contains(project.id))

        let draft = EditorModel(project: Project(name: "New"), store: store)
        draft.renameProject("First edit")
        XCTAssertTrue(draft.saveNow())
        XCTAssertEqual(try store.open(draft.project.id).name, "First edit")
        draft.release()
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
    func testRecoveryUsesOriginalWordsAfterAnotherWindowRelinks() async throws {
        let store = store()
        var project = try store.create(name: "Interview")
        let item = MediaItem(name: "Host", kind: .audio, fileName: "a.m4a", duration: Time(seconds: 1))
        project.media = [item]
        let folder = store.mediaFolder(project.id)
        try Data([1]).write(to: folder.appendingPathComponent(item.fileName))
        try store.save(project)
        let session = session(store)
        let model = try session.openProject(project.id)
        model.renameProject("Local")
        let words = store.folder(project.id).appendingPathComponent("Transcripts")
        let transcripts = TranscriptStore(folder: words, media: project.media)
        let original = Transcript(mediaID: item.id, locale: "en", words: [], speakers: ["Host"])
        try transcripts.saveDetected([item.id: original], streams: [item.id: [0]], chosen: [item.id])
        try transcripts.archiveForRelink(item.id, from: item.fileName, restoring: "b.m4a")
        project.media[0].fileName = "b.m4a"
        try Data([2]).write(to: folder.appendingPathComponent("b.m4a"))
        try store.save(project)
        let replacement = Transcript(mediaID: item.id, locale: "en", words: [], speakers: ["Replacement"])
        try transcripts.save(replacement, streams: [0])
        XCTAssertFalse(session.closeProject())
        let id = try await session.saveCopyAndClose(model)
        let recovered = TranscriptStore(folder: store.folder(id).appendingPathComponent("Transcripts"))
        XCTAssertEqual(recovered.transcript(item.id), original)
        XCTAssertEqual(recovered.confirmedMicrophones[item.id], [0])
        XCTAssertEqual(TranscriptStore(folder: words).transcript(item.id), replacement)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.mediaFolder(id).appendingPathComponent("b.m4a").path))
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
    func testFailedSavePreservesHistoryForRetry() throws {
        let store = store()
        let session = session(store)
        let model = try session.newProject(name: "Saved")
        model.renameProject("Unsaved")
        let id = model.project.id
        let files = FileManager.default
        let backup = store.root.appendingPathComponent("backup")
        let folder = store.folder(id)
        try files.moveItem(at: folder, to: backup)
        try Data([0]).write(to: store.root.appendingPathComponent(id.uuidString))
        XCTAssertFalse(session.closeProject())
        XCTAssertTrue(session.current === model)
        XCTAssertNotNil(model.message)
        XCTAssertTrue(model.canUndo)
        try files.removeItem(at: store.root.appendingPathComponent(id.uuidString))
        try files.moveItem(at: backup, to: folder)
        XCTAssertEqual(try store.open(id).name, "Saved")
        model.message = nil
        XCTAssertTrue(session.closeProject())
        XCTAssertEqual(try store.open(id).name, "Unsaved")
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

    @MainActor
    func testRecoveryKeepsOriginalEditedWordsWhenAnotherWindowRelinksAndOriginalGoesOffline() async throws {
        let store = store()
        var project = try store.create(name: "Guests")
        let mic = MediaItem(name: "Guest", kind: .audio, fileName: "guest.m4a", duration: Time(seconds: 1), hasAudio: true)
        project.media = [mic]
        let media = store.mediaFolder(project.id)
        let originalURL = media.appendingPathComponent(mic.fileName)
        try Data([1]).write(to: originalURL)
        try store.save(project)
        let folder = store.folder(project.id).appendingPathComponent("Transcripts")
        let transcripts = TranscriptStore(folder: folder, media: project.media)
        let word = TranscriptWord(text: "Corrected", start: .zero, duration: Time(seconds: 0.5), speaker: 0)
        let words = Transcript(mediaID: mic.id, locale: "en", words: [word], speakers: ["Guest"])
        try transcripts.saveDetected([mic.id: words], streams: [mic.id: [0]], chosen: [mic.id])
        let session = session(store)
        let model = try session.openProject(project.id)
        model.renameProject("Local")
        try transcripts.archiveForRelink(mic.id, from: mic.fileName, restoring: "replacement.m4a")
        project.media[0].fileName = "replacement.m4a"
        try Data([2]).write(to: media.appendingPathComponent("replacement.m4a"))
        try store.save(project)
        let replacement = Transcript(mediaID: mic.id, locale: "en", words: [], speakers: ["Host"])
        try transcripts.save(replacement, streams: [0])
        try FileManager.default.removeItem(at: originalURL)
        let id = try await session.saveCopyAndClose(model)
        let copy = try store.open(id)
        XCTAssertEqual(copy.mediaItem(mic.id)?.fileName, "")
        let reopened = TranscriptStore(folder: store.folder(id).appendingPathComponent("Transcripts"), media: copy.media)
        XCTAssertEqual(reopened.transcript(mic.id), words)
        XCTAssertEqual(reopened.confirmedMicrophones[mic.id], [0])
        try reopened.checkCurrent([mic.id])
        XCTAssertEqual(TranscriptStore(folder: folder).transcript(mic.id), replacement)
    }

    @MainActor
    func testUnsavedConflictRestartsAsPrivateDraftAndUndoOrCopyRetiresIt() async throws {
        let store = store()
        let session = session(store)
        let model = try session.newProject(name: "Original")
        let id = model.rootProject.id
        model.renameProject("Local")
        try store.rename(id, to: "Other window")
        session.appDidEnterBackground()
        XCTAssertTrue(store.conflicts.protects(id))
        XCTAssertFalse(model.conflictBackupFailed)
        XCTAssertTrue(model.canUndo)
        let cold = ProjectStore(root: store.root)
        cold.conflicts.refresh()
        XCTAssertEqual(cold.conflicts.available.compactMap(\.name), ["Local"])
        XCTAssertThrowsError(try self.session(cold).reviewDeletion(id, name: "Other window")) { error in
            guard case ProjectDeletion.Failure.conflict = error else { return XCTFail("Unexpected error: \(error)") }
        }
        model.undo()
        XCTAssertEqual(model.rootProject.name, "Original")
        XCTAssertFalse(store.conflicts.protects(id))
        XCTAssertTrue(model.canRedo)
        model.redo()
        XCTAssertFalse(model.saveNow())
        XCTAssertTrue(store.conflicts.protects(id))
        let copy = try await session.saveCopyAndClose(model)
        XCTAssertFalse(store.conflicts.protects(id))
        XCTAssertEqual(try store.open(copy).name, "Local copy")
        XCTAssertEqual(try store.open(id).name, "Other window")
    }

    @MainActor
    func testConflictingWindowsKeepDistinctDraftsAndClearOnlyTheirOwn() throws {
        let store = store()
        let first = session(store), second = session(store)
        let a = try first.newProject(name: "Original")
        let id = a.rootProject.id
        let b = try second.openProject(id)
        a.renameProject("One")
        b.renameProject("Two")
        try store.rename(id, to: "Third")
        XCTAssertFalse(a.saveNow())
        XCTAssertFalse(b.saveNow())
        let cold = ProjectStore(root: store.root)
        cold.conflicts.refresh()
        XCTAssertEqual(cold.conflicts.available.compactMap(\.name).sorted(), ["One", "Two"])
        a.undo()
        cold.conflicts.refresh()
        XCTAssertEqual(cold.conflicts.available.compactMap(\.name), ["Two"])
        b.undo()
        XCTAssertTrue(first.closeProject())
        XCTAssertTrue(second.closeProject())
        XCTAssertFalse(store.conflicts.protects(id))
        XCTAssertEqual(try store.open(id).name, "Third")
    }
}
