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
