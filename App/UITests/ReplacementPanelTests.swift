import XCTest

final class ReplacementPanelTests: XCTestCase {
    @MainActor
    func testCancelBulkThenReplaceSingle() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let edit = app.buttons["timeline.edit"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: edit)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        if !red.isSelected { red.tap() }
        edit.tap()
        let replace = app.buttons["clips.replace"]
        XCTAssertTrue(replace.waitForExistence(timeout: 5))
        if !replace.isHittable { app.scrollViews.containing(.button, identifier: "clips.replace").firstMatch.swipeUp() }
        replace.tap()
        let green = app.buttons["Use Green"]
        XCTAssertTrue(green.waitForExistence(timeout: 5))
        capture("Replacement sources", app)
        green.tap()
        let bulk = app.buttons["replace.all"]
        XCTAssertTrue(bulk.waitForExistence(timeout: 5))
        bulk.tap()
        let alert = app.alerts["Replace everywhere?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        capture("Confirm all timelines", app)
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(red.exists)
        app.buttons["Match frame"].tap()
        XCTAssertTrue(app.sliders["Scrub source"].waitForExistence(timeout: 5))
        capture("Match source frame", app)
        let single = app.buttons["replace.selected"]
        if !single.isHittable {
            app.scrollViews.containing(.button, identifier: "replace.selected").firstMatch.swipeUp()
        }
        single.tap()
        XCTAssertTrue(red.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Green,'")).firstMatch.exists)
    }

    @MainActor
    private func capture(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
