import XCTest

final class ProjectsHomeTests: XCTestCase {
    @MainActor
    func testStartAtHomeAndReturnFromEditor() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-projects"]
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let demo = app.buttons["Open Demo"]
        XCTAssertTrue(demo.waitForExistence(timeout: 30))
        XCTAssertTrue(app.buttons["New Project"].exists)
        let home = XCTAttachment(screenshot: app.screenshot())
        home.name = "Projects home"
        home.lifetime = .keepAlways
        add(home)
        demo.tap()
        let back = app.buttons["Back to projects"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: back)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        back.tap()
        XCTAssertTrue(demo.waitForExistence(timeout: 5))
        app.buttons["Options for Demo"].tap()
        XCTAssertTrue(app.buttons["Duplicate"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Rename"].exists)
        XCTAssertTrue(app.buttons["Delete"].exists)
    }
}
