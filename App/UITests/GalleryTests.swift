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
            XCTAssertTrue(app.buttons["gallery.request"].waitForExistence(timeout: 5))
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
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
