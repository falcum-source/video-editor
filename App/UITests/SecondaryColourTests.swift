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
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        if !red.isSelected { red.tap() }
        app.buttons["Effect Controls"].tap()
        let grading = app.buttons["Colour grading"].firstMatch
        XCTAssertTrue(grading.waitForExistence(timeout: 5))
        grading.tap()
        app.descendants(matching: .any)["grade.tool"].firstMatch.tap()
        app.buttons["HSL secondary"].tap()
        let mask = app.switches["Show HSL mask"].firstMatch
        XCTAssertTrue(mask.waitForExistence(timeout: 5))
        mask.tap()
        let menu = app.descendants(matching: .any)["grade.maskPreview"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        menu.tap()
        app.buttons["White / black"].firstMatch.tap()
        let range = app.sliders["Hue range"].firstMatch
        XCTAssertTrue(range.waitForExistence(timeout: 5))
        let original = range.value as? String
        XCTAssertNotNil(original)
        app.buttons["Pick colour"].firstMatch.tap()
        let frame = app.descendants(matching: .any)["grade.sample.frame"].firstMatch
        XCTAssertTrue(frame.waitForExistence(timeout: 12))
        frame.tap()
        XCTAssertTrue(app.buttons["Pick colour"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertNotEqual(range.value as? String, original)
        XCTAssertEqual(mask.value as? String, "1")
        undoInspectorEdit(app, expecting: "Pick HSL colour")
        XCTAssertEqual(range.value as? String, original)
        mask.tap()
        XCTAssertFalse(menu.exists)
        for name in ["Mask blur", "HSL temperature", "HSL tint", "HSL contrast"] {
            let slider = app.sliders[name].firstMatch
            dragInspectorSlider(slider, in: app, from: name == "Mask blur" ? 0 : 0.5, to: 0.7)
            undoInspectorEdit(app, expecting: name)
        }
    }
}
