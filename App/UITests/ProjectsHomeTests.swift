import XCTest

final class ProjectsHomeTests: XCTestCase {
    #if DEBUG
    @MainActor
    func testConflictingWindowCanKeepBothEdits() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-demoSaveConflict"]
        app.launch()
        let alert = app.alerts["Project changed in another window"]
        XCTAssertTrue(alert.waitForExistence(timeout: 30))
        capture(app, "Home offers a safe copy")
        alert.buttons["Keep editing"].tap()
        let home = app.buttons["Back to projects"]
        XCTAssertTrue(home.waitForHittable())
        home.tap()
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Save a copy and go Home"].tap()
        XCTAssertTrue(app.buttons["Open My edit copy"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["Open Other edit"].exists)
    }
    #endif

    @MainActor
    func testStartAtHomeAndReturnFromEditor() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-projects"]
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let demo = app.buttons["Open Demo"]
        XCTAssertTrue(demo.waitForExistence(timeout: 30))
        XCTAssertTrue(app.buttons["New Project"].exists)
        capture(app, "Projects home")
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
        app.buttons["Duplicate"].tap()
        let copy = app.buttons["Open Demo copy"]
        XCTAssertTrue(copy.waitForExistence(timeout: 10))
        XCTAssertTrue(demo.exists)
        capture(app, "Copied project")
        app.buttons["Options for Demo copy"].tap()
        app.buttons["Rename"].tap()
        let alert = app.alerts["Rename project"]
        let field = alert.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "Demo copy".count))
        field.typeText("Trip")
        alert.buttons["Rename"].tap()
        let renamed = app.buttons["Open Trip"]
        XCTAssertTrue(renamed.waitForExistence(timeout: 5))
        app.buttons["Options for Trip"].tap()
        app.buttons["Delete"].tap()
        let confirm = app.alerts["Delete project?"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        capture(app, "Confirm project deletion")
        confirm.buttons["Delete"].tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: renamed)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 5), .completed)
        XCTAssertTrue(demo.exists)
    }

    @MainActor
    func testChangeSizeAndRateTogetherThenUndo() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            return XCTFail("No playable demo project")
        }
        let canvas = app.buttons["project.canvas"].firstMatch
        let rate = app.buttons["project.rate"].firstMatch
        app.buttons["Layout"].tap()
        app.buttons["Project settings"].tap()
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["project.streamLayout"].firstMatch.exists)
        let originalSize = canvas.value as? String
        let originalRate = rate.value as? String
        XCTAssertNotNil(originalSize)
        XCTAssertNotNil(originalRate)
        canvas.tap()
        app.buttons["1920 × 1080"].firstMatch.tap()
        rate.tap()
        app.buttons["60 fps"].firstMatch.tap()
        capture(app, "Change project settings")
        app.buttons["Apply"].tap()
        let undo = app.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        XCTAssertTrue(undo.isEnabled)
        undo.tap()
        app.buttons["Layout"].tap()
        app.buttons["Project settings"].tap()
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))
        XCTAssertEqual(canvas.value as? String, originalSize)
        XCTAssertEqual(rate.value as? String, originalRate)
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
