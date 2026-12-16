import EditorCore
import XCTest
@testable import Editor

final class VersionConflictTests: XCTestCase {
    private func makeFolder(_ project: Project) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try ProjectFile.encode(project).write(to: folder.appendingPathComponent("project.json"))
        return folder
    }

    func testTwoWindowsSeeEachOthersPendingVersionsAndNeverResurrectDeletedSnapshots() throws {
        let project = Project(name: "Cut")
        let folder = try makeFolder(project)
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = VersionKeeper(projectFolder: folder)
        let b = VersionKeeper(projectFolder: folder)
        let first = try XCTUnwrap(a.take(project, kind: .manual, name: "First"))
        let second = try XCTUnwrap(b.take(project, kind: .manual, name: "Second"))
        XCTAssertEqual(a.versions.map(\.id), [second.id, first.id])
        XCTAssertTrue(b.rename(first.id, to: "Keep"))
        XCTAssertEqual(a.versions.last?.name, "Keep")
        XCTAssertEqual(VersionKeeper(projectFolder: folder).versions.map(\.name), ["Second", "Keep"])
        b.remove(first.id)
        XCTAssertFalse(a.rename(first.id, to: "Late rename"))
        let third = try XCTUnwrap(a.take(project, kind: .manual, name: "Third"))
        XCTAssertEqual(b.versions.map(\.id), [third.id, second.id])
        let disk = VersionKeeper(projectFolder: folder)
        XCTAssertEqual(disk.versions.map(\.id), [third.id, second.id])
        XCTAssertThrowsError(try disk.project(of: first))
        XCTAssertEqual(try disk.project(of: second), project)
    }

    func testDelayedPromptsCannotRemoveRenameOrRestoreAnotherWindowsPinnedVersion() throws {
        let project = Project(name: "Cut")
        let folder = try makeFolder(project)
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = VersionKeeper(projectFolder: folder)
        let b = VersionKeeper(projectFolder: folder)
        let prompt = try XCTUnwrap(a.take(project, kind: .automatic, name: "Automatic"))
        XCTAssertTrue(b.rename(prompt.id, to: "Approved delivery"))
        XCTAssertThrowsError(try a.project(of: prompt)) { XCTAssertTrue($0 is VersionKeeper.Changed) }
        XCTAssertFalse(a.rename(prompt.id, to: "Outdated", reviewed: prompt))
        XCTAssertFalse(a.remove(prompt.id, reviewed: prompt))
        let reopened = VersionKeeper(projectFolder: folder)
        let reviewed = try XCTUnwrap(reopened.versions.first)
        XCTAssertTrue(reviewed.isPinned)
        XCTAssertEqual(reviewed.name, "Approved delivery")
        XCTAssertEqual(try a.project(of: reviewed), project)
        XCTAssertTrue(a.rename(reviewed.id, to: "Final", reviewed: reviewed))
        XCTAssertFalse(b.remove(reviewed.id, reviewed: reviewed))
        let fresh = try XCTUnwrap(b.versions.first)
        XCTAssertEqual(fresh.name, "Final")
        XCTAssertTrue(b.remove(fresh.id, reviewed: fresh))
        XCTAssertTrue(VersionKeeper(projectFolder: folder).versions.isEmpty)
    }

    func testChangedOrNewerIndexAndSwappedSnapshotAreProtected() throws {
        let project = Project(name: "Cut")
        let folder = try makeFolder(project)
        defer { try? FileManager.default.removeItem(at: folder) }
        let keeper = VersionKeeper(projectFolder: folder)
        let version = try XCTUnwrap(keeper.take(project, kind: .manual, name: "First"))
        keeper.flush()
        let index = keeper.folder.appendingPathComponent(VersionIndex.indexFileName)
        let file = keeper.folder.appendingPathComponent(version.fileName)
        var changed = try VersionIndex.decode(Data(contentsOf: index))
        XCTAssertTrue(changed.rename(version.id, to: "From elsewhere"))
        try changed.encoded().write(to: index)
        XCTAssertThrowsError(try keeper.project(of: version))
        keeper.remove(version.id)
        keeper.flush()
        XCTAssertEqual(try VersionIndex.decode(Data(contentsOf: index)), changed)
        XCTAssertEqual(try Data(contentsOf: file), try ProjectFile.encode(project))
        var future = changed
        future.format = VersionIndex.currentFormat + 1
        let bytes = try future.encoded()
        try bytes.write(to: index)
        let reopened = VersionKeeper(projectFolder: folder)
        XCTAssertNil(reopened.take(project, kind: .manual, name: "Late"))
        reopened.flush()
        XCTAssertEqual(try Data(contentsOf: index), bytes)
        let recovered = try XCTUnwrap(reopened.versions.first)
        XCTAssertEqual(try reopened.project(of: recovered), project)
        try ProjectFile.encode(Project(name: "Other")).write(to: file)
        XCTAssertThrowsError(try reopened.project(of: recovered))
    }

    @MainActor
    func testStaleEditorCannotChangeVersionsOrRestoreInPlace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        let original = try store.create(name: "Cut")
        let stale = EditorModel(project: original, store: store)
        let version = try XCTUnwrap(stale.saveVersion(name: "First"))
        var newer = original
        newer.name = "Newer"
        try store.save(newer)
        XCTAssertNil(stale.saveVersion(name: "Late"))
        stale.snapshotBefore("Late edit")
        XCTAssertFalse(stale.renameVersion(version.id, to: "Late rename"))
        stale.deleteVersion(version.id)
        do {
            try await stale.restoreVersion(version, asCopy: false)
            XCTFail("A stale editor must not replace the shared recording history")
        } catch AppSession.SessionError.unsaved {}
        let disk = VersionKeeper(projectFolder: store.folder(original.id))
        XCTAssertEqual(disk.versions.map(\.name), ["First"])
        XCTAssertEqual(try disk.project(of: version), original)
        XCTAssertEqual(try ProjectStore(root: root).open(original.id), newer)
    }

    @MainActor
    func testAnotherWindowSavingDuringRelinkReviewLeavesExistingTranscriptAndVersionListAlone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Cut")
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let old = root.appendingPathComponent("Original.m4a")
        try SampleMedia.makeTone(at: old, seconds: 1)
        let item = try await library.importFile(at: old)
        project.media.append(item)
        try store.save(project)
        let editor = EditorModel(project: project, store: store)
        let transcript = Transcript(mediaID: item.id, locale: "en", words: [], speakers: ["Original"])
        try editor.transcripts.saveDetected([item.id: transcript], streams: [item.id: [0]], chosen: [item.id])
        let replacement = root.appendingPathComponent("New.m4a")
        try SampleMedia.makeTone(at: replacement, seconds: 1, frequency: 880)
        var newer = project
        newer.name = "Newer"
        let result = await editor.relink(mediaID: item.id, to: replacement) { _ in
            do { try store.save(newer) } catch { XCTFail(error.localizedDescription) }
            return true
        }
        XCTAssertNil(result)
        XCTAssertEqual(try ProjectStore(root: root.appendingPathComponent("Projects")).open(project.id), newer)
        XCTAssertEqual(editor.rootProject, project)
        XCTAssertTrue(editor.versions.isEmpty)
        XCTAssertEqual(editor.transcripts.transcript(item.id), transcript)
        XCTAssertEqual(editor.transcripts.confirmedMicrophones[item.id], [0])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: library.folder.path), [item.fileName])
    }
}
