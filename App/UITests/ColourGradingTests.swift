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
        scrollInspectorTo(grading, in: app)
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
        let addPoint = app.buttons["Add curve point"]
        scrollInspectorTo(addPoint, in: app)
        addPoint.tap()
        capture("Colour curve and points", app)
        scrollInspectorTo(remove, in: app)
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
        scrollInspectorTo(references, in: app)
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

        let scopes = app.buttons["Scopes"]
        scrollInspectorTo(scopes, in: app)
        scopes.tap()
        let scope = app.descendants(matching: .any)["grade.scopeType"].firstMatch
        scrollInspectorTo(scope, in: app)
        scope.tap()
        app.buttons["Vectorscope"].tap()
        capture("Colour scopes", app)
        scrollInspectorTo(scopes, in: app)
        scopes.tap()
        let export = app.buttons["grade.exportCube"]
        scrollInspectorTo(export, in: app)
        XCTAssertTrue(export.waitForHittable())
        capture("Export cube LUT", app)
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
