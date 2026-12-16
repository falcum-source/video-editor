import UIKit
import XCTest

final class GradeAdjustmentTests: XCTestCase {
    @MainActor
    func testToneCreativeAndVignetteResetIndependently() {
        continueAfterFailure = false
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        if !red.isSelected { red.tap() }
        app.buttons["Effect Controls"].tap()
        let grading = app.buttons["Colour grading"].firstMatch
        XCTAssertTrue(grading.waitForExistence(timeout: 5))
        grading.tap()
        let picker = app.descendants(matching: .any)["grade.tool"].firstMatch
        func choose(_ name: String) {
            XCTAssertTrue(picker.waitForExistence(timeout: 5))
            picker.tap()
            app.buttons[name].tap()
        }

        for (name, label) in [("Tone", "Highlights"), ("Creative", "Vibrance"), ("Vignette", "Vignette amount")] {
            choose(name)
            let slider = app.sliders[label].firstMatch
            XCTAssertTrue(slider.waitForExistence(timeout: 5))
            let before = slider.value as? String
            dragInspectorSlider(slider, in: app, from: 0.5, to: 0.7)
            let reset = app.buttons["Reset \(name.lowercased())"]
            XCTAssertTrue(reset.isEnabled)
            if name == "Tone" {
                let toggle = app.buttons["grade.section.tone"]
                let adjusted = slider.value as? String
                XCTAssertTrue(toggle.waitForExistence(timeout: 5))
                assertMinimumTouchTarget(toggle)
                toggle.tap()
                XCTAssertEqual(toggle.value as? String, "Bypassed")
                XCTAssertFalse(slider.isEnabled)
                XCTAssertEqual(slider.value as? String, adjusted)
                let top = slider.frame.minY
                undoInspectorEdit(app)
                XCTAssertEqual(toggle.value as? String, "On")
                XCTAssertTrue(slider.isEnabled)
                XCTAssertEqual(slider.value as? String, adjusted)
                XCTAssertEqual(slider.frame.minY, top, accuracy: 1)
                toggle.tap()
                choose("Wheels")
                XCTAssertEqual(app.buttons["grade.section.wheels"].value as? String, "On")
                choose("Tone")
                XCTAssertEqual(toggle.value as? String, "Bypassed")
                toggle.tap()
                XCTAssertTrue(slider.isEnabled)
                XCTAssertEqual(slider.value as? String, adjusted)
            }
            if name == "Vignette" {
                reset.tap()
                XCTAssertFalse(reset.isEnabled)
                XCTAssertEqual(slider.value as? String, before)
                undoInspectorEdit(app)
                XCTAssertTrue(reset.isEnabled)
            }
        }
        choose("Creative")
        XCTAssertTrue(app.buttons["Reset creative"].isEnabled)
        app.buttons["Reset creative"].tap()
        XCTAssertFalse(app.buttons["Reset creative"].isEnabled)
        choose("Tone")
        XCTAssertTrue(app.buttons["Reset tone"].isEnabled)
        app.buttons["Reset grade"].tap()
        XCTAssertFalse(app.buttons["Reset grade"].isEnabled)
    }
}
