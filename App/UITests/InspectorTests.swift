import XCTest

final class InspectorTests: XCTestCase {
    @MainActor
    func testClipControlsAndDuplicate() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            XCTFail("No playable demo project")
            return
        }
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        red.tap()
        app.buttons["Effect Controls"].tap()
        XCTAssertTrue(app.buttons["Clip speed"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.sliders["Horizontal position"].exists)
        XCTAssertTrue(app.sliders["Vertical position"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Video clip inspector"
        shot.lifetime = .keepAlways
        add(shot)

        let duplicate = app.buttons["Duplicate clip"]
        XCTAssertTrue(duplicate.exists)
        duplicate.tap()
        XCTAssertTrue(app.buttons["Undo"].isEnabled)
        app.buttons["Undo"].tap()
        XCTAssertTrue(app.buttons["Redo"].isEnabled)
    }
}
