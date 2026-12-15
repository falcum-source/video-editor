import UIKit
import XCTest

final class SceneDetectionTests: XCTestCase {
    @MainActor
    func testPreviewSingleShotWithoutEditing() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let orientation = device.orientation
        device.orientation = .portrait
        defer { device.orientation = orientation }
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
        let settings = app.buttons["Clip settings"]
        if settings.exists { settings.tap() }
        let detect = app.buttons["Scene edit detection"]
        let inspector = app.scrollViews.containing(.button, identifier: "Scene edit detection").firstMatch
        for _ in 0..<12 where !detect.isHittable {
            guard inspector.exists else { break }
            inspector.swipeUp()
        }
        XCTAssertTrue(detect.isHittable)
        detect.tap()
        XCTAssertTrue(app.sliders["Sensitivity"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.sliders["Shortest shot"].exists)
        XCTAssertTrue(app.switches["Ignore flashes"].exists)
        app.buttons["Analyse"].tap()
        // The demo's three colours are separate files. The red one has no internal cuts.
        XCTAssertTrue(app.staticTexts["No scene changes found"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["Apply"].exists)
        XCTAssertFalse(app.buttons["Apply"].isEnabled)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Scene edit detection"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Close scene detection"].tap()
        XCTAssertTrue(app.buttons["Undo"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Undo"].isEnabled)
    }
}
