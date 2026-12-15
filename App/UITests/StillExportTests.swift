import XCTest

final class StillExportTests: XCTestCase {
    @MainActor
    func testFrameAndContactSheet() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["-demo"]
        app.launch()
        let export = app.buttons["Export video"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: export)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        export.tap()
        let stills = app.buttons["Still images"]
        XCTAssertTrue(stills.waitForExistence(timeout: 5))
        stills.tap()
        let frame = app.buttons["Export frame"]
        XCTAssertTrue(frame.waitForExistence(timeout: 5))
        capture("One frame at the playhead", app)
        frame.tap()
        let share = app.buttons["Share images"]
        XCTAssertTrue(share.waitForExistence(timeout: 60))
        XCTAssertTrue(app.buttons["Save to Photos"].exists)
        app.buttons["Back to settings"].tap()
        app.buttons["Frame sequence"].tap()
        let sheet = app.switches["Include contact sheet"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        sheet.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        capture("Frame sequence with a contact sheet", app)
        app.buttons["Export 3 frames"].tap()
        let only = app.switches["Contact sheet only"]
        XCTAssertTrue(only.waitForExistence(timeout: 60))
        XCTAssertTrue(app.staticTexts["1 selected"].exists)
        only.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        XCTAssertTrue(app.staticTexts["4 selected"].waitForExistence(timeout: 5))
        XCTAssertTrue(share.exists)
        capture("Contact sheet and three frames ready to share", app)
    }

    @MainActor
    private func capture(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
