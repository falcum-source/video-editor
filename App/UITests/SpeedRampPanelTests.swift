import XCTest

final class SpeedRampPanelTests: XCTestCase {
    @MainActor
    func testRampPreviewAndUndo() {
        continueAfterFailure = false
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
        app.buttons["Timing settings"].tap()
        let edit = app.buttons["Edit speed ramp"]
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        edit.tap()
        let speed = app.sliders["Key speed"]
        XCTAssertTrue(speed.waitForExistence(timeout: 5))
        app.buttons["Add key at midpoint"].tap()
        XCTAssertTrue(app.staticTexts["Key 2 of 3"].waitForExistence(timeout: 5))
        speed.adjust(toNormalizedSliderPosition: 0.7)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Speed ramp with a faster middle"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["speed.apply"].tap()
        let steady = app.buttons["Clip speed"]
        XCTAssertTrue(steady.waitForExistence(timeout: 5))
        XCTAssertEqual(steady.value as? String, "Ramp · 3 keys")
        app.buttons["Undo"].tap()
        XCTAssertNotEqual(steady.value as? String, "Ramp · 3 keys")
    }
}
