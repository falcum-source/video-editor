import UIKit
import XCTest

final class ClipAttributesTests: XCTestCase {
    @MainActor
    func testRemoveAndPasteColour() {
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
        app.buttons["Effects"].tap()
        app.buttons["Monochrome"].tap()
        let settings = app.buttons["Clip settings"]
        if settings.exists { settings.tap() }

        let menu = app.buttons["Clip attributes"]
        let inspector = app.scrollViews.containing(.button, identifier: "Clip attributes").firstMatch
        for _ in 0..<12 where !menu.isHittable {
            guard inspector.exists else { break }
            inspector.swipeUp()
        }
        XCTAssertTrue(menu.isHittable)
        // Keep the clipboard on a real device untouched.
        #if targetEnvironment(simulator)
        menu.tap()
        app.buttons["Copy clip for attributes"].tap()
        #endif

        menu.tap()
        app.buttons["Remove Attributes"].tap()
        let colour = app.buttons["attributes.Colour"]
        let apply = app.buttons["attributes.apply"]
        XCTAssertTrue(colour.waitForExistence(timeout: 4))
        XCTAssertTrue(colour.isSelected)
        XCTAssertFalse(app.buttons["attributes.Motion"].isSelected)
        capture("Remove attributes", app)
        colour.tap()
        XCTAssertFalse(apply.isEnabled)
        colour.tap()
        apply.tap()
        XCTAssertTrue(menu.waitForExistence(timeout: 4))

        #if targetEnvironment(simulator)
        menu.tap()
        app.buttons["Paste Attributes"].tap()
        XCTAssertTrue(colour.waitForExistence(timeout: 4))
        XCTAssertTrue(colour.isSelected)
        capture("Paste attributes", app)
        apply.tap()
        XCTAssertTrue(menu.waitForExistence(timeout: 4))
        menu.tap()
        app.buttons["Remove Attributes"].tap()
        XCTAssertTrue(colour.waitForExistence(timeout: 4))
        XCTAssertTrue(colour.isSelected)
        app.buttons["Cancel"].tap()
        #endif
    }

    @MainActor
    private func capture(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
