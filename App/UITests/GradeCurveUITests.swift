import XCTest

final class GradeCurveUITests: XCTestCase {
    @MainActor
    func testColourCurvesRememberSeparateAdjustments() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        restoreEditorLayout(app)
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.appears(within: 5))
        if !red.isSelected { red.tap() }
        app.buttons["Effect Controls"].tap()
        let grading = app.buttons["Colour grading"].firstMatch
        scrollInspectorTo(grading, in: app)
        grading.tap()
        let tool = app.descendants(matching: .any)["grade.tool"].firstMatch
        scrollInspectorTo(tool, in: app)
        assertMinimumTouchTarget(app.buttons["Auto colour"])
        assertMinimumTouchTarget(tool)
        tool.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)).tap()
        app.buttons["Curves"].tap()
        let channels = app.buttons["grade.curves.channel"]
        @MainActor func choose(_ title: String) {
            scrollInspectorTo(channels, in: app)
            channels.tap()
            let choice = app.buttons["grade.curves.choose.\(title)"]
            XCTAssertTrue(choice.waitForHittable())
            choice.tap()
            XCTAssertEqual(channels.value as? String, title)
        }
        choose("Hue vs hue")
        let shift = app.sliders["Hue shift"]
        dragInspectorSlider(shift, in: app, from: 0.5, to: 0.7)
        let changed = shift.value as? String
        XCTAssertTrue(changed?.contains("°") == true)
        choose("Hue vs luma")
        XCTAssertTrue(app.sliders["Luma shift at full saturation"].appears(within: 5))
        choose("Luma vs saturation")
        XCTAssertTrue(app.sliders["Input luma"].appears(within: 5))
        choose("Saturation vs saturation")
        XCTAssertTrue(app.sliders["Input saturation"].appears(within: 5))
        dragInspectorSlider(app.sliders["Saturation scale"], in: app, from: 0.5, to: 0.3)
        let reset = app.buttons["Reset curve"]
        scrollInspectorTo(reset, in: app)
        assertMinimumTouchTarget(app.buttons["grade.curves.point"])
        assertMinimumTouchTarget(reset)
        reset.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.9)).tap()
        XCTAssertFalse(reset.isEnabled)
        choose("Hue vs hue")
        XCTAssertEqual(shift.value as? String, changed)
    }
}
