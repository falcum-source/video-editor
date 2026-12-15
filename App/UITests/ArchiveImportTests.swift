import UIKit
import XCTest

final class ArchiveImportTests: XCTestCase {
    @MainActor
    func testOpenAndCloseArchivePicker() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        device.orientation = pad ? .landscapeLeft : .portrait
        defer { device.orientation = original }

        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-projects"]
        app.launch()
        let demo = app.buttons["Open Demo"]
        XCTAssertTrue(demo.waitForExistence(timeout: 30))
        let open = app.buttons["Open archive"]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        open.tap()

        // Stop before opening Files so personal documents never appear in the screenshot.
        let files = app.buttons["Choose archive in Files"]
        XCTAssertTrue(files.waitForExistence(timeout: 5))
        XCTAssertTrue(files.isHittable)
        let bar = app.navigationBars["Open archive"]
        let close = bar.buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = pad ? "Open archive on landscape iPad" : "Open archive on portrait iPhone"
        shot.lifetime = .keepAlways
        add(shot)

        close.tap()
        XCTAssertTrue(files.waitForNonExistence(timeout: 5))
        XCTAssertTrue(demo.waitForExistence(timeout: 5))
        XCTAssertTrue(open.isHittable)
    }
}
