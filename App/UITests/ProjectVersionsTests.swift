import UIKit
import XCTest

final class ProjectVersionsTests: XCTestCase {
    @MainActor
    func testSaveRenameAndReviewVersion() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        defer { device.orientation = original }

        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        app.buttons["Layout"].tap()
        let versions = app.buttons["Versions"]
        XCTAssertTrue(versions.waitForExistence(timeout: 5))
        versions.tap()
        let save = app.buttons["Save version"]
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        save.tap()
        let dialog = app.alerts["Save version"]
        XCTAssertTrue(dialog.waitForExistence(timeout: 5))
        dialog.buttons["Save"].tap()

        let options = app.buttons["Options for Version 1"]
        XCTAssertTrue(options.waitForExistence(timeout: 5))
        options.tap()
        app.buttons["Rename"].tap()
        let rename = app.alerts["Rename version"]
        XCTAssertTrue(rename.waitForExistence(timeout: 5))
        let field = rename.textFields.firstMatch
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)).tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "Version 1".count))
        field.typeText("First cut")
        rename.buttons["Rename"].tap()
        let renamed = app.buttons["Options for First cut"]
        XCTAssertTrue(renamed.waitForExistence(timeout: 5))
        capture(app, "Saved versions")

        renamed.tap()
        XCTAssertTrue(app.buttons["Restore as copy"].waitForExistence(timeout: 5))
        app.buttons["Restore"].tap()
        let restore = app.alerts["Restore version?"]
        XCTAssertTrue(restore.waitForExistence(timeout: 5))
        capture(app, "Review version restore")
        restore.buttons["Cancel"].tap()
        renamed.tap()
        app.buttons["Delete"].tap()
        let delete = app.alerts["Delete version?"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.buttons["Delete"].tap()
        XCTAssertTrue(renamed.waitForNonExistence(timeout: 5))
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["editor.play"].waitForExistence(timeout: 5))
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
