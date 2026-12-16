import XCTest

final class SecondaryStackTests: XCTestCase {
    @MainActor
    func testIndependentCorrectionsMoveAndHideMasksTogether() {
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
        @MainActor func tap(_ button: XCUIElement) {
            scrollInspectorTo(button, in: app)
            button.tap()
        }
        tap(app.buttons["Colour grading"].firstMatch)
        tap(app.descendants(matching: .any)["grade.tool"].firstMatch)
        app.buttons["HSL secondary"].tap()
        let selected = app.buttons["grade.hsl.selection"].firstMatch
        let mask = app.switches["Show HSL mask"].firstMatch
        @MainActor func options(_ name: String) {
            tap(app.buttons["HSL correction options"].firstMatch)
            let item = app.buttons[name].firstMatch
            XCTAssertTrue(item.waitForHittable())
            item.tap()
        }

        tap(mask)
        XCTAssertEqual(mask.value as? String, "1")
        tap(app.buttons["Add HSL correction"])
        XCTAssertEqual(selected.value as? String, "2 of 2")
        XCTAssertEqual(mask.value as? String, "0")
        options("Move earlier")
        XCTAssertEqual(selected.value as? String, "1 of 2")
        XCTAssertEqual(mask.value as? String, "0")
        tap(mask)
        let hide = app.buttons["Hide all HSL masks"].firstMatch
        tap(hide)
        XCTAssertTrue(hide.waitForNonExistence(timeout: 5))
        // The global hide button is below the entire stack of sliders.
        scrollInspectorTo(mask, in: app)
        XCTAssertEqual(mask.value as? String, "0")
        undoInspectorEdit(app, expecting: "Hide HSL masks")
        XCTAssertEqual(mask.value as? String, "1")
        tap(mask)
        tap(selected)
        let second = app.buttons["grade.hsl.choose.1"].firstMatch
        XCTAssertTrue(second.waitForHittable())
        second.tap()
        XCTAssertEqual(mask.value as? String, "1")
        options("Remove HSL correction")
        XCTAssertEqual(selected.value as? String, "1 of 1")
        XCTAssertEqual(mask.value as? String, "0")
        undoInspectorEdit(app, expecting: "Remove HSL correction")
        XCTAssertTrue(hide.waitForExistence(timeout: 5))
    }
}
