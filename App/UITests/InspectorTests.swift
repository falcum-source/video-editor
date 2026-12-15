import XCTest

final class InspectorTests: XCTestCase {
    @MainActor
    func testClipControlsAndDuplicate() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            XCTFail("No playable demo project")
            return
        }
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        if !red.isSelected { red.tap() }
        app.buttons["Effect Controls"].tap()
        XCTAssertTrue(app.buttons["Clip speed"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.sliders["Horizontal position"].exists)
        XCTAssertTrue(app.sliders["Vertical position"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Video clip inspector"
        shot.lifetime = .keepAlways
        add(shot)

        app.buttons["Effects"].tap()
        app.buttons["Monochrome"].tap()
        let reset = app.buttons["Reset Saturation"]
        XCTAssertTrue(reset.waitForExistence(timeout: 3))
        XCTAssertTrue(reset.isEnabled)
        let colour = XCTAttachment(screenshot: app.screenshot())
        colour.name = "Colour controls after Monochrome"
        colour.lifetime = .keepAlways
        add(colour)
        reset.tap()
        XCTAssertFalse(reset.isEnabled)
        XCTAssertTrue(app.buttons["Reset Contrast"].isEnabled)
        app.buttons["Reset all colour"].tap()
        XCTAssertFalse(app.buttons["Reset Contrast"].isEnabled)

        let duplicate = app.buttons["Duplicate clip"]
        // The growing inspector may put the actions several screens below the picture sliders.
        let inspector = app.scrollViews.containing(.button, identifier: "Duplicate clip").firstMatch
        for _ in 0..<8 where !duplicate.isHittable {
            guard inspector.exists else { break }
            inspector.swipeUp()
        }
        XCTAssertTrue(duplicate.isHittable)
        let actions = XCTAttachment(screenshot: app.screenshot())
        actions.name = "Clip actions below the sliders"
        actions.lifetime = .keepAlways
        add(actions)
        duplicate.tap()
        XCTAssertTrue(app.buttons["Undo"].isEnabled)
        app.buttons["Undo"].tap()
        XCTAssertTrue(app.buttons["Redo"].isEnabled)
    }
}
