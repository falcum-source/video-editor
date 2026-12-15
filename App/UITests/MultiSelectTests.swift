import UIKit
import XCTest

final class MultiSelectTests: XCTestCase {
    @MainActor
    func testExtendRemoveAndKeepSelection() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        defer { device.orientation = original }

        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)

        let toggle = app.buttons["timeline.multiselect"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertTrue(toggle.isEnabled)
        XCTAssertEqual(toggle.value as? String, "Off")
        let timeline = app.scrollViews["editor.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))

        // Put the demo's first cut (3 s at 72 pt/s) near the centre, even on a narrow phone.
        let from = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.1))
        let shift = min(216, timeline.frame.width * 0.8)
        from.press(forDuration: 0.1, thenDragTo: from.withOffset(CGVector(dx: -shift, dy: 0)),
                   withVelocity: .slow, thenHoldForDuration: 0.3)
        let red = app.buttons["Red, V1"]
        let green = app.buttons["Green, V1"]
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        XCTAssertTrue(green.waitForExistence(timeout: 5))
        if !red.isSelected { tapMiddle(red, in: timeline) }
        XCTAssertTrue(red.isSelected)
        XCTAssertFalse(green.isSelected)

        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "On")
        tapMiddle(green, in: timeline)
        XCTAssertTrue(red.isSelected)
        XCTAssertTrue(green.isSelected)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Two selected video clips"
        shot.lifetime = .keepAlways
        add(shot)

        // Removing the other clip keeps the inspector on Green.
        tapMiddle(red, in: timeline)
        XCTAssertFalse(red.isSelected)
        XCTAssertTrue(green.isSelected)
        tapMiddle(red, in: timeline)
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "Off")
        XCTAssertTrue(red.isSelected)
        XCTAssertTrue(green.isSelected)

        tapMiddle(green, in: timeline)
        XCTAssertFalse(red.isSelected)
        XCTAssertTrue(green.isSelected)
        XCTAssertFalse(app.buttons["Undo"].isEnabled)
    }

    @MainActor
    private func tapMiddle(_ clip: XCUIElement, in timeline: XCUIElement) {
        // Avoid trim handles and transition buttons at either edge of a partially visible clip.
        let frame = timeline.frame
        let visible = clip.frame.intersection(frame)
        XCTAssertGreaterThan(visible.width, 48)
        XCTAssertFalse(visible.isEmpty)
        let point = CGVector(dx: (visible.midX - frame.minX) / frame.width,
                             dy: (visible.midY - frame.minY) / frame.height)
        timeline.coordinate(withNormalizedOffset: point).tap()
    }
}
