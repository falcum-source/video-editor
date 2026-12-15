import UIKit
import XCTest

final class ProjectBinTests: XCTestCase {
    @MainActor
    func testBrowsePlaceUndoAndReturnToGrid() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = .portrait
        defer { device.orientation = original }

        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        app.buttons["Show media browser"].tap()
        app.buttons["Project media"].tap()
        let bins = app.buttons["Bins"]
        XCTAssertTrue(bins.waitForExistence(timeout: 4))
        bins.tap()
        let blue = app.buttons["Add Blue at playhead"]
        XCTAssertTrue(blue.waitForExistence(timeout: 4))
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
        XCTAssertTrue(bins.waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Add Red at playhead"].exists)
    }
}
