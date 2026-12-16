import UIKit
import XCTest

final class GradeAdjustmentTests: XCTestCase {
    @MainActor
    private func openGrading() -> XCUIApplication {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        restoreEditorLayout(app)
        let red = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'editor.clip.' AND label BEGINSWITH 'Red,'"
        )).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        if !red.isSelected { red.tap() }
        app.buttons["Effect Controls"].tap()
        tap(app.buttons["Colour grading"].firstMatch, in: app)
        return app
    }

    @MainActor
    private func tap(_ control: XCUIElement, in app: XCUIApplication,
                     file: StaticString = #filePath, line: UInt = #line) {
        scrollInspectorTo(control, in: app, file: file, line: line)
        control.tap()
    }

    @MainActor
    private func choose(_ name: String, in app: XCUIApplication) {
        tap(app.descendants(matching: .any)["grade.tool"].firstMatch, in: app)
        let option = app.buttons[name].firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 5))
        option.tap()
        let section = app.buttons["grade.section.\(name.lowercased())"]
        XCTAssertTrue(section.waitForExistence(timeout: 5))
    }

    @MainActor
    func testToneCreativeAndVignetteResetIndependently() {
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        let app = openGrading()
        for (name, label) in [("Tone", "Highlights"), ("Creative", "Vibrance"), ("Vignette", "Vignette amount")] {
            choose(name, in: app)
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
                tap(toggle, in: app)
                XCTAssertEqual(toggle.value as? String, "Bypassed")
                XCTAssertFalse(slider.isEnabled)
                XCTAssertEqual(slider.value as? String, adjusted)
                let top = slider.frame.minY
                undoInspectorEdit(app, expecting: "Bypass Tone")
                XCTAssertEqual(toggle.value as? String, "On")
                XCTAssertTrue(slider.isEnabled)
                XCTAssertEqual(slider.value as? String, adjusted)
                XCTAssertEqual(slider.frame.minY, top, accuracy: 1)
                tap(toggle, in: app)
                choose("Wheels", in: app)
                XCTAssertEqual(app.buttons["grade.section.wheels"].value as? String, "On")
                choose("Tone", in: app)
                XCTAssertEqual(toggle.value as? String, "Bypassed")
                tap(toggle, in: app)
                XCTAssertTrue(slider.isEnabled)
                XCTAssertEqual(slider.value as? String, adjusted)
            }
            if name == "Vignette" {
                tap(reset, in: app)
                XCTAssertFalse(reset.isEnabled)
                XCTAssertEqual(slider.value as? String, before)
                undoInspectorEdit(app, expecting: "Reset vignette")
                XCTAssertTrue(reset.isEnabled)
            }
        }
        choose("Creative", in: app)
        XCTAssertTrue(app.buttons["Reset creative"].isEnabled)
        tap(app.buttons["Reset creative"], in: app)
        XCTAssertFalse(app.buttons["Reset creative"].isEnabled)
        choose("Tone", in: app)
        XCTAssertTrue(app.buttons["Reset tone"].isEnabled)
        tap(app.buttons["Reset grade"], in: app)
        XCTAssertFalse(app.buttons["Reset grade"].isEnabled)
    }

    @MainActor
    func testNeutralGradeKeysEnableResetAndStayInTheirSection() {
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        let app = openGrading()
        let sections = [("Tone", "Highlights"), ("Creative", "Vibrance"), ("Vignette", "Vignette amount")]
        for (name, label) in sections {
            choose(name, in: app)
            let reset = app.buttons["Reset \(name.lowercased())"]
            XCTAssertFalse(reset.isEnabled)
            tap(app.buttons["Add \(label) keyframe"], in: app)
            XCTAssertTrue(app.buttons["Remove \(label) keyframe"].waitForExistence(timeout: 5))
            XCTAssertTrue(reset.isEnabled)
            XCTAssertTrue(app.buttons["Reset grade"].isEnabled)
        }
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Vignette keyframes"
        shot.lifetime = .keepAlways
        add(shot)
        tap(app.buttons["Reset vignette"], in: app)
        XCTAssertTrue(app.buttons["Add Vignette amount keyframe"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Reset vignette"].isEnabled)
        undoInspectorEdit(app, expecting: "Reset vignette")
        XCTAssertTrue(app.buttons["Remove Vignette amount keyframe"].waitForExistence(timeout: 5))
        choose("Creative", in: app)
        tap(app.buttons["Reset creative"], in: app)
        XCTAssertTrue(app.buttons["Add Vibrance keyframe"].waitForExistence(timeout: 5))
        choose("Tone", in: app)
        XCTAssertTrue(app.buttons["Remove Highlights keyframe"].waitForExistence(timeout: 5))
        tap(app.buttons["Reset grade"], in: app)
        XCTAssertTrue(app.buttons["Add Highlights keyframe"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Reset grade"].isEnabled)
        choose("Vignette", in: app)
        XCTAssertTrue(app.buttons["Add Vignette amount keyframe"].waitForExistence(timeout: 5))
    }
}
