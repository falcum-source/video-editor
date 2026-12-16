import EditorCore
import XCTest
@testable import Editor

final class EditorCommandTargetTests: XCTestCase {
    func testDetachedWindowOnlyAcceptsHistoryEvenForRemappedKeys() {
        let actions = ActionSpec.all.map(\.id)
        XCTAssertTrue(actions.allSatisfy(EditorCommandScope.sequence.accepts))
        XCTAssertEqual(Set(actions.filter(EditorCommandScope.inspector.accepts)), ["edit.undo", "edit.redo"])
        XCTAssertFalse(EditorCommandScope.inspector.accepts("media.paste"))
    }

    func testPaletteDismissalOrPasteCannotRetargetAnEdit() {
        let first = NSObject(), other = NSObject()
        let a = UUID(), b = UUID(), nested = UUID()
        let initial = Project(name: "Shared")
        func target(editor: NSObject = first, project: Project = initial, path: [UUID] = [],
                    primary: UUID = a, selection: Set<UUID> = [a, b]) -> EditorCommandTarget {
            EditorCommandTarget(editor: ObjectIdentifier(editor), project: project, path: path,
                                primary: primary, selection: selection)
        }
        let captured = target()
        XCTAssertEqual(captured, target(selection: [b, a]))
        XCTAssertNotEqual(captured, target(editor: other))
        XCTAssertNotEqual(captured, target(path: [nested]))
        XCTAssertNotEqual(captured, target(primary: b))
        XCTAssertNotEqual(captured, target(selection: [a]))
        var edited = initial
        edited.masterVolume = 0.5
        XCTAssertNotEqual(captured, target(project: edited))
    }
}
