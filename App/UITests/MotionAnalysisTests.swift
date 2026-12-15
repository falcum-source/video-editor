import UIKit
import XCTest

final class MotionAnalysisTests: XCTestCase {
    @MainActor
    func testMotionToolsAndMissingLowerTrack() {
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
        let analysis = app.buttons["motion.analysis"]
        XCTAssertTrue(analysis.waitForExistence(timeout: 5))
        analysis.tap()
        let tool = app.buttons["motion.tool"]
        XCTAssertTrue(tool.waitForExistence(timeout: 5))
        for name in ["Stabilize", "Auto reframe", "Attach to motion"] {
            if name != "Stabilize" {
                tool.tap()
                app.buttons[name].tap()
            }
            if name == "Attach to motion" {
                XCTAssertFalse(app.buttons["Apply"].firstMatch.isEnabled)
            } else {
                let slider = app.sliders["Smoothness"]
                XCTAssertTrue(slider.waitForExistence(timeout: 4))
                slider.adjust(toNormalizedSliderPosition: 0.75)
            }
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
        }
        app.buttons["Cancel"].tap()
        XCTAssertTrue(tool.waitForNonExistence(timeout: 4))
    }
}
