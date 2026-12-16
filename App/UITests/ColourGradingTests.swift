import XCTest

final class ColourGradingTests: XCTestCase {
    @MainActor
    func testGradeAndUndo() {
        XCUIDevice.shared.orientation = .portrait
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            return XCTFail("No playable demo project")
        }
        restoreEditorLayout(app)
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        if !red.isSelected { red.tap() }
        app.buttons["Effect Controls"].tap()
        let grading = app.buttons["Colour grading"].firstMatch
        XCTAssertTrue(grading.waitForExistence(timeout: 5))
        grading.tap()
        let tool = app.descendants(matching: .any)["grade.tool"].firstMatch
        let luma = app.sliders["Luma"].firstMatch
        XCTAssertTrue(luma.waitForExistence(timeout: 5))
        let originalLuma = luma.value as? String
        XCTAssertNotNil(originalLuma)
        dragInspectorSlider(luma, in: app, from: 0.5, to: 0.65)
        XCTAssertTrue(app.buttons["Reset Lift"].isEnabled)
        capture("Colour wheels", app)
        undoInspectorEdit(app, expecting: "Luma")
        XCTAssertEqual(luma.value as? String, originalLuma)
        XCTAssertFalse(app.buttons["Reset Lift"].isEnabled)

        scrollInspectorTo(tool, in: app)
        tool.tap()
        app.buttons["Curves"].tap()
        let remove = app.buttons["Remove curve point"]
        XCTAssertTrue(remove.waitForExistence(timeout: 4))
        app.buttons["Add curve point"].tap()
        capture("Colour curve and points", app)
        remove.tap()
        scrollInspectorTo(tool, in: app)
        tool.tap()
        app.buttons["HSL secondary"].tap()
        let mask = app.switches["Show HSL mask"].firstMatch
        XCTAssertTrue(mask.waitForExistence(timeout: 4))
        scrollInspectorTo(mask, in: app)
        mask.tap()
        XCTAssertTrue(app.buttons["Hide HSL mask"].waitForExistence(timeout: 4))
        capture("HSL selection", app)
        scrollInspectorTo(mask, in: app)
        mask.tap()
        scrollInspectorTo(tool, in: app)
        tool.tap()
        app.buttons["Match colour"].tap()
        let references = app.buttons["Match to clip"]
        XCTAssertTrue(references.waitForExistence(timeout: 4))
        references.tap()
        let green = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Green' AND label CONTAINS ' · '")).firstMatch
        XCTAssertTrue(green.waitForExistence(timeout: 4))
        green.tap()
        XCTAssertTrue(app.buttons["Remove match"].waitForExistence(timeout: 12))
        let strength = app.sliders["Match strength"]
        let original = strength.value as? String
        dragInspectorSlider(strength, in: app, from: 1, to: 0.4)
        XCTAssertNotEqual(strength.value as? String, original)
        let lightness = app.switches["Match lightness"]
        scrollInspectorTo(lightness, in: app)
        lightness.tap()
        XCTAssertEqual(lightness.value as? String, "0")
        capture("Colour matching", app)
        undoInspectorEdit(app, expecting: "Match lightness")
        XCTAssertEqual(lightness.value as? String, "1")
        undoInspectorEdit(app, expecting: "Match strength")
        XCTAssertEqual(strength.value as? String, original)

        app.buttons["Scopes"].tap()
        let scope = app.descendants(matching: .any)["grade.scopeType"].firstMatch
        XCTAssertTrue(scope.waitForExistence(timeout: 5))
        scope.tap()
        app.buttons["Vectorscope"].tap()
        capture("Colour scopes", app)
        app.buttons["Scopes"].tap()
        scrollInspectorTo(app.buttons["Reset grade"], in: app)
        app.buttons["Reset grade"].tap()
        XCTAssertFalse(app.buttons["Reset grade"].isEnabled)
    }

    @MainActor
    private func capture(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
