import XCTest

final class RelinkMediaTests: XCTestCase {
    @MainActor
    func testScanAnIntactProject() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-projects"]
        app.launch()
        let options = app.buttons["Options for Demo"]
        XCTAssertTrue(options.waitForExistence(timeout: 30))
        options.tap()
        app.buttons["Relink media"].tap()
        XCTAssertTrue(app.staticTexts["All media linked"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Find all in folder"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Verified project copies"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Projects"].tap()
        XCTAssertTrue(options.waitForExistence(timeout: 5))
    }
}
