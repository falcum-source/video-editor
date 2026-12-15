import UIKit
import XCTest

final class ArchiveExportTests: XCTestCase {
    @MainActor
    func testPrepareProjectArchive() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        defer { device.orientation = original }

        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-projects"]
        app.launch()
        let menu = app.buttons["Options for Demo"]
        XCTAssertTrue(menu.waitForExistence(timeout: 30))
        menu.tap()
        let archive = app.buttons["Export archive"]
        XCTAssertTrue(archive.waitForExistence(timeout: 5))
        archive.tap()
        let all = app.buttons["All media"]
        XCTAssertTrue(all.waitForExistence(timeout: 5))
        XCTAssertTrue(all.isSelected)
        XCTAssertFalse(app.buttons["Save a copy"].exists)
        app.buttons["Used parts only"].tap()
        let handles = app.descendants(matching: .any)["archive.handles"]
        XCTAssertTrue(handles.waitForExistence(timeout: 5))
        // Demo projects must never offer a write into the tester's personal iCloud Drive.
        XCTAssertFalse(app.buttons["Save to iCloud Drive"].exists)
        XCTAssertTrue(app.buttons["Prepare for sharing"].isEnabled)
        capture(app, "Archive media and handles")

        app.buttons["Project only (no media)"].tap()
        XCTAssertTrue(handles.waitForNonExistence(timeout: 5))
        let prepare = app.buttons["Prepare for sharing"]
        if !prepare.isHittable { app.swipeUp() }
        prepare.tap()
        XCTAssertTrue(app.buttons["Save a copy"].waitForExistence(timeout: 30))
        XCTAssertTrue(app.buttons["Share archive"].exists)
        XCTAssertTrue(app.staticTexts["Save this temporary archive in Files before closing. Choose iCloud Drive there if available."].exists)
        XCTAssertFalse(app.staticTexts["Saved in the iCloud Drive folder. Sync may still be in progress."].exists)
        XCTAssertTrue(app.staticTexts["Media will need to be relinked."].exists)
        capture(app, "Archive ready to share")
        app.buttons["Done"].tap()
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
