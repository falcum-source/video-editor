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
        let faces = app.buttons["Blur faces"]
        XCTAssertTrue(faces.waitForExistence(timeout: 5))
        faces.tap()
        let pixelate = app.buttons["Pixelate"]
        XCTAssertTrue(pixelate.waitForExistence(timeout: 5))
        pixelate.tap()
        XCTAssertTrue(pixelate.isSelected)
        XCTAssertTrue(app.buttons["Find and cover faces"].isEnabled)
        XCTAssertTrue(app.sliders["Mask strength"].exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Review every frame'")).firstMatch.exists)
        let faceShot = XCTAttachment(screenshot: app.screenshot())
        faceShot.name = "Review face coverage and privacy warning"
        faceShot.lifetime = .keepAlways
        add(faceShot)
        app.buttons["Close"].tap()
        app.buttons["Add mask"].tap()
        app.buttons["Rectangle"].tap()
        let treatment = app.buttons["Mask treatment"]
        XCTAssertTrue(treatment.waitForExistence(timeout: 5))
        treatment.tap()
        app.buttons["Blur"].tap()
        let strength = app.sliders["Mask strength"]
        XCTAssertTrue(strength.waitForExistence(timeout: 5))
        let originalStrength = strength.value as? String
        XCTAssertNotNil(originalStrength)
        dragInspectorSlider(strength, in: app, from: 0.2, to: 0.5)
        undoInspectorEdit(app, expecting: "Mask strength")
        XCTAssertEqual(strength.value as? String, originalStrength)
        undoInspectorEdit(app, expecting: "Mask treatment")
        XCTAssertTrue(app.sliders["Mask strength"].waitForNonExistence(timeout: 5))
        let addKey = app.buttons["Add Mask Position X keyframe"]
        XCTAssertTrue(addKey.waitForExistence(timeout: 5))
        addKey.tap()
        let tracking = app.buttons["Track mask"]
        XCTAssertTrue(tracking.waitForExistence(timeout: 5))
        tracking.tap()
        let follow = app.switches["Follow size"]
        XCTAssertTrue(follow.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Start tracking"].isEnabled)
        let earlier = app.switches["Include earlier source frames"]
        XCTAssertTrue(earlier.exists)
        earlier.tap()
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
