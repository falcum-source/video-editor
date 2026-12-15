import XCTest

final class ProjectScreenTests: XCTestCase {
    @MainActor
    func testBrowseAndCreateInDemoStore() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let playable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                                 object: app.buttons["editor.play"])
        guard XCTWaiter.wait(for: [playable], timeout: 30) == .completed else {
            XCTFail("No playable demo project")
            return
        }
        app.buttons["Layout"].tap()
        app.buttons["Projects"].tap()
        XCTAssertTrue(app.buttons["Open Demo"].waitForExistence(timeout: 5))
        capture(app, "Projects")
        app.buttons["New Project"].tap()
        let field = app.textFields["Project name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        capture(app, "New project")
        field.tap()
        field.typeText("Trip")
        app.buttons["Create"].tap()
        let opened = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                               object: app.buttons["Add media"])
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 10), .completed)
        app.buttons["Layout"].tap()
        app.buttons["Projects"].tap()
        XCTAssertTrue(app.buttons["Open Trip"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Open Demo"].exists)
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
