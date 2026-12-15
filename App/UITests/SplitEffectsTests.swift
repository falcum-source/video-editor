import UIKit
import XCTest

final class SplitEffectsTests: XCTestCase {
    @MainActor
    func testApplyPresetWithControlsVisible() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        defer { XCUIDevice.shared.orientation = .portrait }
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            XCTFail("No playable demo project")
            return
        }
        app.buttons["Layout"].tap()
        app.buttons["Restore layout"].tap()
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        if !red.isSelected { red.tap() }
        app.buttons["Layout"].tap()
        app.descendants(matching: .any)["Show both effects panels"].firstMatch.tap()
        let preset = app.buttons["Monochrome"]
        XCTAssertTrue(preset.waitForExistence(timeout: 4))
        preset.tap()
        XCTAssertTrue(app.buttons["Reset Saturation"].waitForExistence(timeout: 4))
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            let reset = app.buttons["Reset Saturation"]
            XCTAssertTrue(reset.waitForExistence(timeout: 4))
            XCTAssertTrue(reset.isEnabled)
            XCTAssertTrue(preset.exists)
            XCTAssertFalse(preset.frame.intersects(reset.frame))
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = orientation == .portrait ? "Split effects portrait" : "Split effects landscape"
            shot.lifetime = .keepAlways
            add(shot)
        }
        app.buttons["Layout"].tap()
        app.buttons["Restore layout"].tap()
        if UIDevice.current.userInterfaceIdiom == .pad {
            app.buttons["Combine effects tabs"].tap()
        }
        XCTAssertTrue(app.buttons["Effect Controls"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["Reset Saturation"].exists)
        app.buttons["Layout"].tap()
        app.buttons["Restore layout"].tap()
    }
}
