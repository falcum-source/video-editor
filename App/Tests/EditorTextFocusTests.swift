import UIKit
import XCTest
@testable import Editor

final class EditorTextFocusTests: XCTestCase {
    // Exercise UIKit's actual UITextInput conformance without making a test
    // window key or depending on the simulator's software keyboard setting.
    private final class Field: UITextField {
        var editing = false
        var allowsEnd = true
        var attempts = 0
        override var isFirstResponder: Bool { editing }
        override func resignFirstResponder() -> Bool {
            attempts += 1
            if allowsEnd { editing = false }
            return allowsEnd
        }
    }

    @MainActor
    func testTapOnlyEndsEditingInItsOwnHierarchyAndRespectsValidation() {
        let editor = UIView(), panel = UIView(), otherEditor = UIView()
        let current = Field(), other = Field()
        editor.addSubview(panel)
        panel.addSubview(current)
        otherEditor.addSubview(other)
        other.editing = true
        XCTAssertEqual(EditorTextFocus.leaveField(in: editor), .idle)
        current.editing = true
        current.allowsEnd = false
        XCTAssertEqual(EditorTextFocus.leaveField(in: editor), .blocked)
        XCTAssertTrue(current.editing)
        current.allowsEnd = true
        XCTAssertEqual(EditorTextFocus.leaveField(in: editor), .ended)
        XCTAssertFalse(current.editing)
        XCTAssertTrue(other.editing)
        XCTAssertEqual(other.attempts, 0)
    }
}
