import UIKit
import XCTest

final class ProjectStarterTests: XCTestCase {
    @MainActor
    func testStartingFromHomeAndKeepingManualSetup() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        defer { device.orientation = original }
        device.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-projects"]
        app.launch()
        let demo = app.buttons["Open Demo"]
        XCTAssertTrue(demo.waitForHittable(timeout: 30))
        checkSources(app, "Start with existing projects")

        // Only the isolated demo store is used. Exercise the real empty state.
        app.buttons["Options for Demo"].tap()
        let delete = app.buttons["Delete"].firstMatch
        XCTAssertTrue(delete.waitForHittable())
        delete.tap()
        let confirm = app.alerts["Delete project?"].buttons["Delete"]
        XCTAssertTrue(confirm.waitForHittable())
        confirm.tap()
        let blank = app.buttons["projects.blank"]
        XCTAssertTrue(blank.waitForHittable())
        XCTAssertFalse(demo.exists)
        assertMinimumTouchTarget(blank)
        checkSources(app, "First edit portrait")
        device.orientation = .landscapeLeft
        checkSources(app, "First edit landscape")

        device.orientation = .portrait
        XCTAssertTrue(blank.waitForHittable())
        blank.tap()
        XCTAssertTrue(app.textFields["Project name"].waitForHittable())
        app.buttons["Cancel"].tap()
        XCTAssertTrue(blank.waitForHittable())
        XCTAssertFalse(app.buttons["Open Untitled"].exists)
        blank.tap()
        let create = app.buttons["Create"]
        XCTAssertTrue(create.waitForHittable())
        create.tap()
        XCTAssertTrue(app.buttons["browser.files"].waitForHittable(timeout: 15))
        XCTAssertTrue(app.buttons["gallery.request"].isHittable)
        app.buttons["Show preview"].tap()
        let add = app.buttons["Add media to begin"]
        XCTAssertTrue(add.waitForHittable())
        assertMinimumTouchTarget(add)
        add.tap()
        XCTAssertTrue(app.buttons["browser.files"].waitForHittable())
        XCTAssertTrue(app.scrollViews["editor.timeline"].exists)
    }

    @MainActor
    func testLargeTextKeepsBothSourcesReachable() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        defer { device.orientation = original }
        device.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-projects", "-UIPreferredContentSizeCategoryName",
                               "UICTContentSizeCategoryAccessibilityXXL"]
        app.launch()
        XCTAssertTrue(app.buttons["projects.photos"].waitForHittable(timeout: 30))
        checkSources(app, "Home with larger text")
        XCTAssertGreaterThan(app.buttons["projects.files"].frame.minY, app.buttons["projects.photos"].frame.maxY)
    }

    @MainActor
    private func checkSources(_ app: XCUIApplication, _ name: String) {
        let photos = app.buttons["projects.photos"]
        let files = app.buttons["projects.files"]
        for button in [photos, files] {
            XCTAssertTrue(button.waitForHittable())
            assertMinimumTouchTarget(button)
        }
        XCTAssertFalse(photos.frame.intersects(files.frame))
        XCTAssertEqual(photos.label, "Start from Photos")
        XCTAssertEqual(files.label, "Start from Files")
        let shot = XCTAttachment(screenshot: app.editorScreenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
