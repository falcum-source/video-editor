import XCTest

final class NearbyTests: XCTestCase {
    @MainActor
    func testNearby() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-projects"]
        app.launch()
        XCTAssertTrue(app.buttons["Nearby transfer"].waitForExistence(timeout: 20))
        app.buttons["Nearby transfer"].tap()
        XCTAssertTrue(app.buttons["Receive"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Send files"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Nearby transfer"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Close"].tap()
    }
}
