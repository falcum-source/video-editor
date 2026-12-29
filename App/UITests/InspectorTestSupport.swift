import UIKit
import XCTest

private extension XCUIElement {
    /// Avoid the first polling delay for a completed edit. Use the same
    /// predicate and full timeout when the inspector is still changing.
    @MainActor
    func matchesInspectorState(_ predicate: NSPredicate, timeout: TimeInterval) -> Bool {
        // Each predicate starts with exists, including the first evaluation.
        if predicate.evaluate(with: self) { return true }
        let ready = XCTNSPredicateExpectation(predicate: predicate, object: self)
        return XCTWaiter.wait(for: [ready], timeout: timeout) == .completed
    }
}

extension XCTestCase {
    /// Move through the inspector's empty side padding. Swiping from its
    /// centre can grab the wheel, a curve point or another slider instead.
    @MainActor
    func scrollInspectorTo(_ control: XCUIElement, in app: XCUIApplication,
                           file: StaticString = #filePath, line: UInt = #line) {
        guard control.exists || control.waitForExistence(timeout: 5) else {
            return XCTFail("Missing inspector control \(control)", file: file, line: line)
        }
        let inspector = app.scrollViews["editor.clipInspector"].firstMatch
        var viewport: CGRect?
        if inspector.exists {
            var previousY: CGFloat?
            var stalled = false
            for _ in 0..<12 {
                let panel = inspector.frame, target = control.frame
                guard panel.height > 44, panel.width > 20, !target.isEmpty else { break }
                if target.minY >= panel.minY && target.maxY <= panel.maxY && control.isHittable {
                    if control.isEnabled { return }
                    break
                }
                // XCTest reports the whole ScrollView, including the inset
                // under a docked keyboard. Don't start a drag on the keys.
                var view = panel
                let keyboard = app.keyboards.firstMatch
                if keyboard.exists {
                    let covered = panel.intersection(keyboard.frame)
                    if !covered.isNull, covered.width >= panel.width - 1, covered.maxY >= panel.maxY - 1 {
                        view.size.height = covered.minY - panel.minY
                    }
                }
                viewport = view
                guard view.height > 44 else { break }
                let distance = target.midY - view.midY
                guard abs(distance) > 6 else { break }
                // Use this fresh frame for both the movement check and the next
                // drag. An intercepted gesture gets a retry on the other edge.
                if let previousY {
                    let moved = abs(target.midY - previousY) >= 1
                    if !moved && stalled { break }
                    stalled = !moved
                }
                previousY = target.midY
                // The inspector can extend to the bottom of the phone. Keep
                // both endpoints clear of the Home gesture, in the 10 pt gutter.
                let x = stalled ? 8 / view.width : 1 - 8 / view.width
                let y: CGFloat = distance > 0 ? 0.82 : 0.18
                let delta = min(0.64, abs(distance) / view.height)
                let fraction = view.height / panel.height
                let start = inspector.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y * fraction))
                let endY = (y + (distance > 0 ? -delta : delta)) * fraction
                let end = inspector.coordinate(withNormalizedOffset: CGVector(dx: x, dy: endY))
                start.press(forDuration: 0.08, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
            }
        }
        XCTAssertTrue(control.waitForHittable(within: viewport), "Cannot reach \(control.debugDescription)",
                      file: file, line: line)
    }

    /// Use one continuous gesture. Inspector values include degrees, percentages,
    /// and discrete quality levels, so the displayed value isn't a thumb position.
    @MainActor
    func dragInspectorSlider(_ slider: XCUIElement, in app: XCUIApplication, from: CGFloat, to: CGFloat,
                             file: StaticString = #filePath, line: UInt = #line) {
        scrollInspectorTo(slider, in: app, file: file, line: line)
        let before = slider.value as? String
        let width = slider.frame.width
        let origin = slider.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
        func point(_ fraction: CGFloat) -> XCUICoordinate {
            origin.withOffset(CGVector(dx: 16 + fraction * (width - 32), dy: 0))
        }
        point(from).press(forDuration: 0.15, thenDragTo: point(to), withVelocity: .slow, thenHoldForDuration: 0.2)
        if let before {
            let moved = NSPredicate(format: "exists == true AND value != %@", before)
            XCTAssertTrue(slider.matchesInspectorState(moved, timeout: 4),
                          "Inspector slider did not change from \(before). \(slider.debugDescription)",
                          file: file, line: line)
        }
    }

    @MainActor
    func undoInspectorEdit(_ app: XCUIApplication, expecting action: String? = nil,
                           file: StaticString = #filePath, line: UInt = #line) {
        let undo = app.buttons["editor.undo"].firstMatch
        let enabled = NSPredicate(format: "exists == true AND enabled == true")
        guard undo.matchesInspectorState(enabled, timeout: 5) else {
            return XCTFail("Transport Undo missing or disabled after editing. \(undo.debugDescription)",
                           file: file, line: line)
        }
        // The narrow Program panel scrolls horizontally. Only scroll when a
        // control is enabled but clipped, never to bypass a live edit.
        let strip = app.scrollViews["editor.transportScroll"].firstMatch
        for _ in 0..<3 {
            guard !undo.isHittable, strip.exists else { break }
            if undo.frame.midX < strip.frame.midX { strip.swipeRight() }
            else { strip.swipeLeft() }
        }
        guard undo.waitForHittable() else {
            return XCTFail("Transport Undo enabled but obscured. \(undo.debugDescription)", file: file, line: line)
        }
        if let action {
            let committed = NSPredicate(format: "exists == true AND value == %@", action)
            guard undo.matchesInspectorState(committed, timeout: 4) else {
                return XCTFail("Expected Undo \(action). \(undo.debugDescription)", file: file, line: line)
            }
        }
        let name = action ?? (undo.value as? String)
        undo.tap()
        let redo = app.buttons["editor.redo"].firstMatch
        let completed = name.map { NSPredicate(format: "exists == true AND enabled == true AND value == %@", $0) }
            ?? enabled
        XCTAssertTrue(redo.matchesInspectorState(completed, timeout: 5),
                      "Redo should contain the action just undone", file: file, line: line)
    }
}
