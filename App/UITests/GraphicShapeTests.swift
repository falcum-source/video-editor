import XCTest

final class GraphicShapeTests: XCTestCase {
    @MainActor
    func testStarWithoutWordsAndCurvedWidth() {
        continueAfterFailure = false
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        app.buttons["Add title"].tap()
        app.buttons["Add shape"].tap()
        app.buttons["Star"].tap()
        app.buttons["Done"].firstMatch.tap()
        let star = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Star,'")).firstMatch
        XCTAssertTrue(star.waitForExistence(timeout: 5))
        XCTAssertTrue(star.isSelected)
        app.buttons["Effect Controls"].tap()
        let key = app.buttons["Add shape keyframe"]
        XCTAssertTrue(key.waitForExistence(timeout: 5))
        key.tap()
        app.buttons["Shape keyframe options"].tap()
        app.descendants(matching: .any)["Ease in and out"].firstMatch.tap()
        XCTAssertEqual(app.buttons["Shape keyframe options"].value as? String, "Ease in and out")
        capture(app, "Star with animated width")
        app.buttons["Shape style"].tap()
        app.switches["Gradient"].tap()
        XCTAssertTrue(app.switches["Radial"].waitForExistence(timeout: 3))
        capture(app, "Gradient and outline")
        app.buttons["Apply"].tap()
        app.buttons["Remove shape keyframe"].tap()
        XCTAssertTrue(key.waitForExistence(timeout: 3))
        app.buttons["Undo"].tap()
        XCTAssertTrue(app.buttons["Remove shape keyframe"].waitForExistence(timeout: 3))
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
