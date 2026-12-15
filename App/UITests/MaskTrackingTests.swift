import UIKit
import XCTest

final class MaskTrackingTests: XCTestCase {
    @MainActor
    func testReviewTrackingWithoutAnalysingFootage() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = .portrait
        defer { device.orientation = original }

        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        if !red.isSelected { red.tap() }
        app.buttons["Effect Controls"].tap()
        let masks = app.buttons["Masks settings"]
        if masks.waitForExistence(timeout: 2) { masks.tap() }
        app.buttons["Add mask"].tap()
        app.buttons["Rectangle"].tap()
        let addKey = app.buttons["Add Mask Position X keyframe"]
        XCTAssertTrue(addKey.waitForExistence(timeout: 5))
        addKey.tap()
        let tracking = app.buttons["Track mask"]
        XCTAssertTrue(tracking.waitForExistence(timeout: 5))
        tracking.tap()
        let follow = app.switches["Follow size"]
        XCTAssertTrue(follow.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Start tracking"].isEnabled)
        XCTAssertTrue(app.staticTexts["Tracking replaces position and size keyframes in the tracked range."].exists)
        follow.tap()
        XCTAssertTrue(app.staticTexts["Tracking replaces position keyframes in the tracked range."].exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Review mask tracking and replacement warning"
        shot.lifetime = .keepAlways
        add(shot)

        app.buttons["Close"].tap()
        XCTAssertTrue(app.buttons["Remove Mask Position X keyframe"].waitForExistence(timeout: 5))
        app.buttons["Undo"].tap()
        XCTAssertTrue(addKey.waitForExistence(timeout: 5))
    }
}
