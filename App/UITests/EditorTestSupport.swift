import UIKit
import XCTest

extension XCUIApplication {
    /// Xcode sometimes crops the landscape iPad app to the portrait screen
    /// bounds, dropping the right dock. Capture the full demo display there.
    @MainActor
    func editorScreenshot() -> XCUIScreenshot {
        UIDevice.current.userInterfaceIdiom == .pad ? XCUIScreen.main.screenshot() : screenshot()
    }
}

extension XCUIElement {
    // XCTest waits a polling interval before its first existence check.
    // Once the preceding action has settled, most controls already exist.
    @MainActor
    func appears(within timeout: TimeInterval) -> Bool {
        exists || waitForExistence(timeout: timeout)
    }

    @MainActor
    func waitForHittable(timeout: TimeInterval = 5, within viewport: CGRect? = nil) -> Bool {
        // Do not ask XCTest for an activation point before a control has a
        // frame inside its scroll view. Recheck geometry on every retry.
        let predicate = NSPredicate { object, _ in
            guard let element = object as? XCUIElement, element.exists, element.isEnabled else { return false }
            let frame = element.frame
            guard !frame.isEmpty else { return false }
            if let viewport, !viewport.contains(CGPoint(x: frame.midX, y: frame.midY)) { return false }
            return element.isHittable
        }
        if predicate.evaluate(with: self) { return true }
        let ready = XCTNSPredicateExpectation(predicate: predicate, object: self)
        return XCTWaiter.wait(for: [ready], timeout: timeout) == .completed
    }
}

extension XCTestCase {
    @MainActor
    func assertMinimumTouchTarget(_ element: XCUIElement, name: String = "",
                                  file: StaticString = #filePath, line: UInt = #line) {
        // Screen-space CGRect subtraction can return 43.99999999999997 for 44 pt.
        let minimum = CGFloat(44) - CGFloat(2048).ulp
        let size = element.frame.size
        XCTAssertGreaterThanOrEqual(size.width, minimum, name, file: file, line: line)
        XCTAssertGreaterThanOrEqual(size.height, minimum, name, file: file, line: line)
    }

    @MainActor
    func restoreEditorLayout(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let layout = app.buttons["Layout"]
        XCTAssertTrue(layout.waitForHittable(), file: file, line: line)
        layout.tap()
        restoreFromOpenMenu(app, file: file, line: line)
    }

    @MainActor
    func restoreFromOpenMenu(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let restore = app.buttons["Restore layout"]
        XCTAssertTrue(restore.waitForHittable(), file: file, line: line)
        restore.tap()
    }

    @MainActor
    @discardableResult
    func floatFromOpenMenu(_ name: String, in app: XCUIApplication,
                           file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let action = app.buttons["Float " + name]
        XCTAssertTrue(action.waitForHittable(), file: file, line: line)
        action.tap()
        // A Layout menu command also says Dock. Verify the actual floating
        // window and its button, even if the system menu is still dismissing.
        let dock = app.buttons["panel.dock." + name]
        XCTAssertTrue(dock.waitForHittable(), file: file, line: line)
        XCTAssertEqual(dock.label, "Dock " + name, file: file, line: line)
        assertMinimumTouchTarget(dock, file: file, line: line)
        return dock
    }
}
