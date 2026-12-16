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
        app.revealClipActions()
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
        let split = app.buttons["Cut at each scene change"]
        let shots = app.buttons["Make subclips in a new bin"]
        XCTAssertEqual(split.value as? String, "On")
        XCTAssertEqual(shots.value as? String, "Off")
        split.tap()
        shots.tap()
        XCTAssertEqual(split.value as? String, "Off")
        XCTAssertEqual(shots.value as? String, "On")
        let bin = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'scene.newBin' AND label BEGINSWITH 'New bin,'")).firstMatch
        XCTAssertTrue(bin.waitForExistence(timeout: 3))
        XCTAssertTrue(bin.label.contains("Red shots"))
        app.buttons["Analyse"].tap()
        // The demo's three colours are separate files. The red one has no internal cuts.
        XCTAssertTrue(app.staticTexts["No scene changes found"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["Apply"].exists)
        XCTAssertFalse(app.buttons["Apply"].isEnabled)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Scene detection with shot bin only"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Close scene detection"].tap()
        XCTAssertTrue(app.buttons["Undo"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Undo"].isEnabled)
    }
}
