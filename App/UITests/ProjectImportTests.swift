import XCTest

final class ProjectImportTests: XCTestCase {
    @MainActor
    func testReviewAndSaveEDLInDemoStore() {
        let app = XCUIApplication()
        continueAfterFailure = false
        let edl = """
        TITLE: Road test
        001  CAM1  V  C  00:00:00:00 00:00:03:00 01:00:00:00 01:00:03:00
        * SOURCE FILE: /Footage/drive.mov
        """
        // Pass the multiline file as one launch argument, including its original line breaks.
        app.launchArguments = ["-demo", "-demoImportEDL", Data(edl.utf8).base64EncodedString()]
        app.launch()
        let playable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                                 object: app.buttons["editor.play"])
        guard XCTWaiter.wait(for: [playable], timeout: 30) == .completed else {
            XCTFail("No playable demo project")
            return
        }
        app.buttons["Layout"].tap()
        app.buttons["Projects"].tap()
        let start = app.buttons["Import Project"]
        XCTAssertTrue(start.waitForHittable())
        start.tap()
        let sample = app.buttons["Preview sample EDL"]
        XCTAssertTrue(sample.waitForHittable())
        capture(app, "Import project")
        sample.tap()
        let save = app.buttons["Save as new project"]
        let warning = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS 'was assumed'")).firstMatch
        XCTAssertTrue(warning.waitForExistence(timeout: 5))
        capture(app, "Review EDL")
        app.buttons["import.frameRate"].firstMatch.tap()
        app.buttons["25 fps"].firstMatch.tap()
        let updated = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: warning)
        XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 5), .completed)
        if !save.isHittable { app.swipeUp() }
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        save.tap()
        XCTAssertTrue(app.buttons["Locate drive.mov"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Find all in folder"].exists)
        XCTAssertTrue(app.staticTexts["/Footage/drive.mov"].exists)
        capture(app, "Relink media")
        app.buttons["Projects"].tap()
        let options = app.buttons["Options for Road test"]
        XCTAssertTrue(options.waitForExistence(timeout: 5))
        options.tap()
        app.buttons["Relink media"].tap()
        XCTAssertTrue(app.buttons["Locate drive.mov"].waitForExistence(timeout: 5))
        capture(app, "Resume relinking from library")
        app.buttons["Open project"].tap()
        XCTAssertTrue(app.buttons["Layout"].waitForExistence(timeout: 5))
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
