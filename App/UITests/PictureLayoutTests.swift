import UIKit
import XCTest

final class PictureLayoutTests: XCTestCase {
    @MainActor
    func testBrowseLayoutsAndUndoPictureInPicture() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let old = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = old }
        app.launchArguments = ["-demo"]
        app.launch()
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 30))
        if !red.isSelected { red.tap() }
        app.buttons["Effect Controls"].tap()
        app.buttons["Motion settings"].tap()
        let layouts = app.buttons["Picture layouts"]
        XCTAssertTrue(layouts.waitForExistence(timeout: 4))
        layouts.tap()
        let mode = app.buttons["layout.mode"]
        XCTAssertTrue(mode.waitForExistence(timeout: 4))
        for name in ["Split screen", "Facecam", "Picture in picture"] {
            mode.tap()
            app.buttons[name].tap()
            XCTAssertTrue(mode.waitForExistence(timeout: 3))
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
        }
        let apply = app.buttons["layout.apply"]
        apply.tap()
        XCTAssertTrue(apply.waitForNonExistence(timeout: 4))
        let scale = app.textFields["Scale value"]
        XCTAssertTrue(scale.waitForExistence(timeout: 4))
        XCTAssertNotEqual(scale.value as? String, "100")
        app.buttons["Undo"].tap()
        XCTAssertEqual(scale.value as? String, "100")
    }
}
