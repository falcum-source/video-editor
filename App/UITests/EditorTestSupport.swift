import UIKit
import XCTest

extension XCUIElement {
    @MainActor
    func waitForHittable(timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "exists == true AND enabled == true AND hittable == true")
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
        let restore = app.buttons["Restore layout"]
        XCTAssertTrue(restore.waitForHittable(), file: file, line: line)
        restore.tap()
    }
}
