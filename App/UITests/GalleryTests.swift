import UIKit
import XCTest

final class GalleryTests: XCTestCase {
    @MainActor
    func testGalleryAndProjectMediaShareTheBrowser() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            XCTFail("No playable demo project")
            return
        }

        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            let landscape = orientation == .landscapeLeft
            let docked = landscape && UIDevice.current.userInterfaceIdiom == .pad
            if !docked {
                XCTAssertTrue(app.buttons["Show media browser"].waitForExistence(timeout: 5))
                app.buttons["Show media browser"].tap()
            }
            // Leave Photos permission untouched. Test the entry point even on an empty simulator.
            let photos = app.buttons["gallery.request"]
            let files = app.buttons["browser.files"]
            XCTAssertTrue(photos.waitForHittable())
            XCTAssertTrue(files.waitForHittable())
            assertMinimumTouchTarget(photos)
            assertMinimumTouchTarget(files)
            XCTAssertTrue(photos.frame.intersection(files.frame).isEmpty)
            XCTAssertTrue(app.buttons["Gallery"].isSelected)
            XCTAssertTrue(app.scrollViews["editor.timeline"].exists)
            let suffix = landscape ? " landscape" : " portrait"
            capture(app, "Gallery" + suffix)
            app.buttons["Project media"].tap()
            let add = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Add Red'")).firstMatch
            XCTAssertTrue(add.waitForExistence(timeout: 5))
            capture(app, "Project media" + suffix)
            app.buttons["Gallery"].tap()
            if !docked { app.buttons["Show preview"].tap() }
        }
    }

    @MainActor
    func testFindFromGalleryUsesProjectMediaWithoutRequestingPhotos() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        defer { device.orientation = original }
        device.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXL"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        app.buttons["Show media browser"].tap()
        let find = app.buttons["gallery.find"]
        XCTAssertTrue(find.waitForHittable())
        assertMinimumTouchTarget(find)
        find.tap()
        let field = app.textFields["project.search"]
        XCTAssertTrue(field.waitForHittable())
        XCTAssertTrue(app.buttons["Project media"].isSelected)
        XCTAssertTrue(app.buttons["Back to projects"].isHittable)
        app.buttons["Gallery"].tap()
        XCTAssertTrue(app.buttons["gallery.request"].waitForHittable())
        XCTAssertTrue(app.buttons["browser.files"].isHittable)
        XCTAssertFalse(field.exists)
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
