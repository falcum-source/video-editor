import Combine
import EditorCore
import XCTest
@testable import Editor

final class VersionRestoreDraftTests: XCTestCase {
    @MainActor
    func testEditWhileSavingSafetyCopyCancelsRestoreAndPreservesUndo() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        let original = try store.create(name: "Original")
        let editor = EditorModel(project: original, store: store)
        defer { editor.retire(); editor.versionKeeper.flush() }
        let target = try XCTUnwrap(editor.saveVersion(name: "First"))
        XCTAssertTrue(editor.renameProject("First unsaved edit"))
        let pending = editor.rootProject
        var changed = false
        // The safety copy is announced after enqueueing but before restore
        // awaits its disk verification. Inject an edit at exactly that point.
        let observation = editor.versionKeeper.$versions.sink { versions in
            guard !changed, versions.first?.kind == .beforeOperation else { return }
            changed = true
            XCTAssertTrue(editor.renameProject("Newer edit"))
        }
        defer { observation.cancel() }
        do {
            try await editor.restoreVersion(target, asCopy: false)
            XCTFail("Restore replaced a newer edit")
        } catch AppSession.SessionError.unsaved {}
        XCTAssertTrue(changed)
        XCTAssertEqual(editor.rootProject.name, "Newer edit")
        let backup = try XCTUnwrap(editor.versions.first { $0.kind == .beforeOperation })
        XCTAssertEqual(try editor.versionKeeper.project(of: backup), pending)
        editor.undo()
        XCTAssertEqual(editor.rootProject, pending)
    }
}
