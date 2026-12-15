import XCTest

final class ProjectRecoveryTests: XCTestCase {
    @MainActor
    func testReviewAndDismissRecoveryOffers() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-projects", "-demoRecovery"]
        app.launch()
        let recover = app.buttons["Recover Morning drive"]
        XCTAssertTrue(recover.waitForExistence(timeout: 30))
        XCTAssertFalse(app.buttons["Recover Evening"].exists)
        capture(app, "Recovery notices")
        recover.tap()
        let alert = app.alerts["Recover Morning drive?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.buttons["Recover and open"].exists)
        capture(app, "Review saved version")
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(recover.waitForExistence(timeout: 5))
        app.buttons["Dismiss recovery for Morning drive"].tap()
        XCTAssertTrue(recover.waitForNonExistence(timeout: 5))
        let missing = app.buttons["Dismiss recovery for Evening"]
        XCTAssertTrue(missing.waitForExistence(timeout: 5))
        missing.tap()
        XCTAssertTrue(missing.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Open Demo"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testStaleOfferLeavesTheDemoAlone() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-projects", "-demoRecovery"]
        app.launch()
        let recover = app.buttons["Recover Morning drive"]
        XCTAssertTrue(recover.waitForExistence(timeout: 30))
        recover.tap()
        let confirm = app.alerts["Recover Morning drive?"].buttons["Recover and open"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        // The demo only supplies a launch notice. A fresh scan finds no damaged project.
        confirm.tap()
        let changed = app.alerts["Projects"]
        XCTAssertTrue(changed.waitForExistence(timeout: 10))
        XCTAssertTrue(changed.staticTexts["This project changed since launch. Reopen the app to check it again."].exists)
        changed.buttons["OK"].tap()
        XCTAssertTrue(recover.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Open Demo"].waitForExistence(timeout: 5))
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
