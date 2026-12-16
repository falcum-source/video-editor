import XCTest

final class StillExportTests: XCTestCase {
    @MainActor
    func testFrameAndContactSheet() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["-demo"]
        app.launch()
        openExportSheet(in: app)
        openExportDestination("Still images", in: app)
        let frame = app.buttons["Export frame"]
        XCTAssertTrue(frame.waitForHittable())
        capture("One frame at the playhead", app)
        frame.tap()
        let share = app.buttons["Share images"]
        XCTAssertTrue(share.waitForExistence(timeout: 60))
        XCTAssertTrue(app.buttons["Save to Photos"].exists)
        let back = app.buttons["Back to settings"]
        if !back.isHittable { app.swipeUp() }
        XCTAssertTrue(back.waitForHittable())
        back.tap()
        let sequence = app.buttons["Frame sequence"]
        XCTAssertTrue(sequence.waitForHittable())
        sequence.tap()
        let sheet = app.switches["Include contact sheet"]
        XCTAssertTrue(sheet.waitForHittable())
        sheet.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        capture("Frame sequence with a contact sheet", app)
        let batch = app.buttons["Export 3 frames"]
        XCTAssertTrue(batch.waitForHittable())
        batch.tap()
        let only = app.switches["Contact sheet only"]
        XCTAssertTrue(only.waitForHittable(timeout: 60))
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
