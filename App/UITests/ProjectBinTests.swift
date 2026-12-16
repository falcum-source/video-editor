import UIKit
import XCTest

final class ProjectBinTests: XCTestCase {
    /// The portrait editor has a browser button. On a landscape iPad the
    /// same project browser is already docked beside Program.
    @MainActor private func openProjectMedia() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        let browser = app.buttons["Show media browser"]
        XCTAssertTrue(browser.waitForHittable())
        browser.tap()
        let media = app.buttons["Project media"]
        XCTAssertTrue(media.waitForHittable())
        media.tap()
        return app
    }

    @MainActor
    func testBrowsePlaceUndoAndReturnToGrid() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = .portrait
        defer { device.orientation = original }
        let app = openProjectMedia()
        let bins = app.buttons["Bins"]
        XCTAssertTrue(bins.appears(within: 4))
        let search = app.buttons["Find project media"]
        let list = app.buttons["Show media list"]
        let grid = app.buttons["Show media grid"]
        XCTAssertTrue(search.waitForHittable())
        let bar = search.frame
        if grid.exists { grid.tap() }
        XCTAssertTrue(list.waitForHittable())
        list.tap()
        let manage = app.buttons["Manage Red"]
        XCTAssertTrue(manage.waitForHittable())
        let red = app.buttons["Add Red at playhead"]
        XCTAssertTrue((red.value as? String)?.contains("1 use") == true)
        XCTAssertEqual(search.frame, bar)
        XCTAssertTrue(grid.waitForHittable())
        let media = XCTAttachment(screenshot: app.screenshot())
        media.name = "Project media list and timeline usage"
        media.lifetime = .keepAlways
        add(media)
        grid.tap()
        XCTAssertTrue(list.waitForHittable())
        XCTAssertEqual(search.frame, bar)
        XCTAssertFalse(manage.exists)
        bins.tap()
        let blue = app.buttons["Add Blue at playhead"]
        XCTAssertTrue(blue.appears(within: 4))
        let back = app.buttons["Back to project media"]
        XCTAssertTrue(back.exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Project bins and source clips"
        shot.lifetime = .keepAlways
        add(shot)

        let undo = app.buttons["Undo"]
        XCTAssertFalse(undo.isEnabled)
        blue.tap()
        XCTAssertTrue(undo.isEnabled)
        undo.tap()
        XCTAssertFalse(undo.isEnabled)
        back.tap()
        XCTAssertTrue(bins.appears(within: 4))
        XCTAssertTrue(app.buttons["Add Red at playhead"].exists)
    }

    @MainActor
    func testSaveSearchAndInspectMatchingClip() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = .portrait
        defer { device.orientation = original }
        let app = openProjectMedia()
        let bins = app.buttons["Bins"]
        XCTAssertTrue(bins.waitForHittable())
        bins.tap()
        app.buttons["Find project media"].tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForHittable())
        search.tap()
        search.typeText("Blue\n")
        let save = app.buttons["Save search"]
        XCTAssertTrue(save.waitForHittable())
        save.tap()
        app.alerts["New smart bin"].buttons["Save"].tap()
        let inspect = app.buttons["Manage Blue"]
        XCTAssertTrue(inspect.waitForHittable())
        XCTAssertFalse(app.buttons["Manage Red"].exists)
        inspect.tap()
        XCTAssertTrue(app.buttons["Save name and notes"].waitForExistence(timeout: 4))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Inspect media in a saved smart bin"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
