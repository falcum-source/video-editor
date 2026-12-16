import XCTest

final class SecondaryColourTests: XCTestCase {
    @MainActor
    func testPickBeforeMaskAndUndo() {
        XCUIDevice.shared.orientation = .portrait
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].firstMatch.waitForHittable(timeout: 30))
        restoreEditorLayout(app)
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        if !red.isSelected { red.tap() }
        app.buttons["Effect Controls"].tap()
        let grading = app.buttons["Colour grading"].firstMatch
        scrollInspectorTo(grading, in: app)
        grading.tap()
        let tool = app.descendants(matching: .any)["grade.tool"].firstMatch
        scrollInspectorTo(tool, in: app)
        tool.tap()
        app.buttons["HSL secondary"].tap()
        let mask = app.switches["Show HSL mask"].firstMatch
        scrollInspectorTo(mask, in: app)
        mask.tap()
        let menu = app.descendants(matching: .any)["grade.maskPreview"].firstMatch
        scrollInspectorTo(menu, in: app)
        menu.tap()
        app.buttons["White / black"].firstMatch.tap()
        let range = app.sliders["Hue range"].firstMatch
        XCTAssertTrue(range.waitForExistence(timeout: 5))
        let original = range.value as? String
        XCTAssertNotNil(original)
        let pick = app.buttons["Pick colour"].firstMatch
        scrollInspectorTo(pick, in: app)
        pick.tap()
        let frame = app.descendants(matching: .any)["grade.sample.frame"].firstMatch
        XCTAssertTrue(frame.waitForExistence(timeout: 12))
        scrollInspectorTo(frame, in: app)
        frame.tap()
        XCTAssertTrue(app.buttons["Pick colour"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertNotEqual(range.value as? String, original)
        XCTAssertEqual(mask.value as? String, "1")
        undoInspectorEdit(app, expecting: "Pick HSL colour")
        XCTAssertEqual(range.value as? String, original)

        // Merely choosing another correction changes no clip data, but the
        // pending sample must close because the input picture has changed.
        let add = app.buttons["Add HSL correction"].firstMatch
        scrollInspectorTo(add, in: app)
        add.tap()
        let current = app.buttons["grade.hsl.selection"].firstMatch
        XCTAssertEqual(current.value as? String, "2 of 2")
        scrollInspectorTo(pick, in: app)
        pick.tap()
        XCTAssertTrue(frame.waitForExistence(timeout: 12))
        scrollInspectorTo(current, in: app)
        current.tap()
        let first = app.buttons["grade.hsl.choose.0"].firstMatch
        XCTAssertTrue(first.waitForHittable())
        first.tap()
        XCTAssertTrue(frame.waitForNonExistence(timeout: 5))
        XCTAssertTrue(pick.waitForExistence(timeout: 5))
        XCTAssertEqual(current.value as? String, "1 of 2")
        XCTAssertEqual(mask.value as? String, "1")
        scrollInspectorTo(mask, in: app)
        mask.tap()
        XCTAssertTrue(menu.waitForNonExistence(timeout: 5))
        for name in ["Mask blur", "HSL temperature", "HSL tint", "HSL contrast"] {
            let slider = app.sliders[name].firstMatch
            dragInspectorSlider(slider, in: app, from: name == "Mask blur" ? 0 : 0.5, to: 0.7)
            undoInspectorEdit(app, expecting: name)
        }
    }
}
