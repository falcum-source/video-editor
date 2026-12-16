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
        scrollInspectorTo(analysis, in: app)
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
            if name == "Auto reframe" {
                let zoom = app.switches["reframe.zoom"].firstMatch
                XCTAssertTrue(zoom.waitForHittable())
                let height = app.sliders["Face height"].firstMatch
                let warning = app.staticTexts["reframe.warning"].firstMatch
                XCTAssertFalse(height.exists)
                XCTAssertTrue(warning.waitForExistence(timeout: 4))
                XCTAssertFalse(warning.label.contains("scale"))
                zoom.tap()
                XCTAssertTrue(height.waitForHittable())
                XCTAssertTrue(warning.label.contains("scale keyframes"))
                height.adjust(toNormalizedSliderPosition: 0.8)
                XCTAssertTrue(app.buttons["Apply"].firstMatch.isEnabled)
                zoom.tap()
                XCTAssertTrue(height.waitForNonExistence(timeout: 4))
                XCTAssertFalse(warning.label.contains("scale"))
                zoom.tap()
                XCTAssertTrue(height.waitForHittable())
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
