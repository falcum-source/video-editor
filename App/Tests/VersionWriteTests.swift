import EditorCore
import XCTest
@testable import Editor

final class VersionWriteTests: XCTestCase {
    func testImmediateReopenAndCopySeePendingVersionAndRename() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        let project = try store.create(name: "Cut")
        let folder = store.folder(project.id)
        let keeper = VersionKeeper(projectFolder: folder)
        let version = try XCTUnwrap(keeper.take(project, kind: .manual, name: "First"))
        let reopened = VersionKeeper(projectFolder: folder)
        XCTAssertEqual(reopened.versions.first?.id, version.id)
        XCTAssertEqual(try reopened.project(of: version), project)
        XCTAssertTrue(reopened.rename(version.id, to: "Final"))
        let copy = try store.duplicate(project.id)
        let duplicate = VersionKeeper(projectFolder: store.folder(copy.id))
        let saved = try XCTUnwrap(duplicate.versions.first)
        XCTAssertEqual(saved.name, "Final")
        XCTAssertEqual(try duplicate.project(of: saved), project)
    }

    func testDeleteCannotLeaveOrRecreateRecoverySnapshots() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        let project = try store.create(name: "Cut")
        let folder = store.folder(project.id)
        let keeper = VersionKeeper(projectFolder: folder)
        keeper.projectSaved(project)
        let version = try XCTUnwrap(keeper.versions.first)
        XCTAssertTrue(store.delete(project.id))
        // Even a late rename or snapshot from a second editor must not restore the folder.
        _ = keeper.rename(version.id, to: "Late rename")
        keeper.take(project, kind: .manual, name: "Late save")
        keeper.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertFalse(store.contains(project.id))
    }
}
