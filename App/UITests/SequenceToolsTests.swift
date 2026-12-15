import XCTest

final class SequenceToolsTests: XCTestCase {
    @MainActor
    func testNestOpenAdjustAndReturn() {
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
        let nest = app.buttons["clips.sequence.nest"]
        XCTAssertTrue(nest.waitForExistence(timeout: 5))
        nest.tap()
        let compound = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Nested sequence'")).firstMatch
        XCTAssertTrue(compound.waitForExistence(timeout: 10))
        edit.tap()
        let open = app.buttons["clips.sequence.open"]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        if !open.isHittable {
            app.scrollViews.containing(.button, identifier: "clips.sequence.open").firstMatch.swipeUp()
        }
        XCTAssertTrue(app.buttons["clips.sequence.unnest"].exists)
        capture("Compound clip actions", app)
        open.tap()
        let path = app.buttons["sequence.path"]
        XCTAssertTrue(path.waitForExistence(timeout: 5))
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        app.buttons["Add media"].tap()
        let adjustment = app.buttons["Adjustment layer"]
        XCTAssertTrue(adjustment.waitForExistence(timeout: 5))
        adjustment.tap()
        let layer = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Adjustment layer,'")).firstMatch
        XCTAssertTrue(layer.waitForExistence(timeout: 5))
        capture("Adjustment inside nested sequence", app)
        path.tap()
        app.buttons["Main"].tap()
        XCTAssertTrue(path.waitForNonExistence(timeout: 5))
        XCTAssertTrue(compound.waitForExistence(timeout: 5))
        XCTAssertFalse(layer.exists)
    }

    @MainActor
    private func capture(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
