import UIKit
import XCTest

final class CreatorTemplateTests: XCTestCase {
    @MainActor
    func testEditAndUndoYouTubeTemplate() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        defer { device.orientation = original }

        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let enabled = NSPredicate(format: "exists == true AND enabled == true")
        let ready = XCTNSPredicateExpectation(predicate: enabled, object: app.buttons["editor.play"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        let undo = app.buttons["Undo"]
        XCTAssertFalse(undo.isEnabled)
        app.buttons["Add media"].tap()
        app.buttons["Graphic templates"].tap()
        let creators = app.segmentedControls.buttons["Creators"]
        XCTAssertTrue(creators.waitForExistence(timeout: 5))
        creators.tap()
        let youtube = app.buttons["creator.youtube"]
        XCTAssertTrue(youtube.waitForExistence(timeout: 5))
        capture(app, "Creator templates")
        youtube.tap()

        let count = app.textFields["creator.detail"]
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        if !count.isHittable { app.swipeUp() }
        let originalCount = "128K subscribers"
        XCTAssertEqual(count.value as? String, originalCount)
        count.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        count.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: originalCount.count))
        let replacement = "246K subscribers"
        count.typeText(replacement)
        XCTAssertEqual(count.value as? String, replacement)
        capture(app, "YouTube audience count")
        app.buttons["Add template"].tap()

        let added = XCTNSPredicateExpectation(predicate: enabled, object: undo)
        XCTAssertEqual(XCTWaiter.wait(for: [added], timeout: 5), .completed)
        undo.tap()
        let reverted = XCTNSPredicateExpectation(predicate: enabled, object: app.buttons["Redo"])
        XCTAssertEqual(XCTWaiter.wait(for: [reverted], timeout: 5), .completed)
        XCTAssertFalse(undo.isEnabled)
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
