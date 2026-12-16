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
    func undoInspectorEdit(_ app: XCUIApplication, expecting action: String? = nil,
                           file: StaticString = #filePath, line: UInt = #line) {
        let undo = app.buttons["editor.undo"].firstMatch
        let enabled = NSPredicate(format: "exists == true AND enabled == true")
        let ready = XCTNSPredicateExpectation(predicate: enabled, object: undo)
        guard XCTWaiter.wait(for: [ready], timeout: 5) == .completed else {
            return XCTFail("Transport Undo missing or disabled after editing. \(undo.debugDescription)",
                           file: file, line: line)
        }
        // The narrow Program panel scrolls horizontally. Only scroll when a
        // control is enabled but clipped, never to bypass a live edit.
        let strip = app.scrollViews["editor.transportScroll"].firstMatch
        for _ in 0..<3 where !undo.isHittable && strip.exists {
            if undo.frame.midX < strip.frame.midX { strip.swipeRight() }
            else { strip.swipeLeft() }
        }
        guard undo.waitForHittable() else {
            return XCTFail("Transport Undo enabled but obscured. \(undo.debugDescription)", file: file, line: line)
        }
        if let action {
            let committed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", action), object: undo)
            guard XCTWaiter.wait(for: [committed], timeout: 4) == .completed else {
                return XCTFail("Expected Undo \(action). \(undo.debugDescription)", file: file, line: line)
            }
        }
        let name = undo.value as? String
        undo.tap()
        let redo = app.buttons["editor.redo"].firstMatch
        let completed = name.map { NSPredicate(format: "exists == true AND enabled == true AND value == %@", $0) }
            ?? enabled
        let complete = XCTNSPredicateExpectation(predicate: completed, object: redo)
        XCTAssertEqual(XCTWaiter.wait(for: [complete], timeout: 5), .completed,
                       "Redo should contain the action just undone", file: file, line: line)
    }
}
