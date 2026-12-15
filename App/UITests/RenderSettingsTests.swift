import UIKit
import XCTest

final class RenderSettingsTests: XCTestCase {
    @MainActor
    func testInspectPreviewRendering() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        defer { device.orientation = original }
        device.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait

        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        app.buttons["Layout"].tap()
        let settings = app.buttons["Render cache"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        let limit = app.buttons["Cache limit"]
        XCTAssertTrue(limit.waitForExistence(timeout: 5))
        XCTAssertTrue(app.switches["Render when idle"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Render cache"
        shot.lifetime = .keepAlways
        add(shot)

        let proxies = app.buttons["Proxies and storage"]
        XCTAssertTrue(proxies.isHittable)
        proxies.tap()
        let measure = app.buttons["Refresh storage"]
        XCTAssertTrue(measure.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Make all proxies"].exists)
        let proxyShot = XCTAttachment(screenshot: app.screenshot())
        proxyShot.name = "Proxy mode and storage"
        proxyShot.lifetime = .keepAlways
        add(proxyShot)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(limit.waitForExistence(timeout: 5))

        limit.tap()
        XCTAssertTrue(app.buttons["5 GB"].waitForExistence(timeout: 4))
        let choices = XCTAttachment(screenshot: app.screenshot())
        choices.name = "Render storage limits"
        choices.lifetime = .keepAlways
        add(choices)
    }
}
