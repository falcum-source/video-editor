import UIKit
import XCTest

extension XCTestCase {
    /// Use one continuous gesture. Inspector values include degrees, percentages,
    /// and discrete quality levels, so the displayed value isn't a thumb position.
    @MainActor
    func dragInspectorSlider(_ slider: XCUIElement, in app: XCUIApplication, from: CGFloat, to: CGFloat,
                             file: StaticString = #filePath, line: UInt = #line) {
        guard slider.waitForExistence(timeout: 5) else {
            return XCTFail("Missing inspector slider", file: file, line: line)
        }
        let id = slider.identifier.isEmpty ? slider.label : slider.identifier
        let inspector = app.scrollViews.containing(.slider, identifier: id).firstMatch
        for _ in 0..<5 where !slider.isHittable && inspector.exists {
            if slider.frame.midY < inspector.frame.midY { inspector.swipeDown(velocity: .slow) }
            else { inspector.swipeUp(velocity: .slow) }
        }
        guard slider.waitForHittable() else {
            return XCTFail("Cannot drag \(id)", file: file, line: line)
        }
        let before = slider.value as? String
        let width = slider.frame.width
        let origin = slider.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
        func point(_ fraction: CGFloat) -> XCUICoordinate {
            origin.withOffset(CGVector(dx: 16 + fraction * (width - 32), dy: 0))
        }
        point(from).press(forDuration: 0.15, thenDragTo: point(to), withVelocity: .slow, thenHoldForDuration: 0.2)
        if let before {
            let moved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND value != %@", before),
                                                  object: slider)
            XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 4), .completed, file: file, line: line)
        }
    }

    @MainActor
    func undoInspectorEdit(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let undo = app.buttons["Undo"]
        guard undo.waitForHittable() else {
            return XCTFail("Undo unavailable after inspector change", file: file, line: line)
        }
        undo.tap()
        let complete = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                                object: app.buttons["Redo"])
        XCTAssertEqual(XCTWaiter.wait(for: [complete], timeout: 4), .completed, file: file, line: line)
    }
}
