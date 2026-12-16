import XCTest

final class GradeCurveUITests: XCTestCase {
    @MainActor
    func testColourCurvesRememberSeparateAdjustments() {
        continueAfterFailure = false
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
        app.descendants(matching: .any)["grade.tool"].firstMatch.tap()
        app.buttons["Curves"].tap()
        let channels = app.buttons["grade.curves.channel"]
        func choose(_ title: String) {
            XCTAssertTrue(channels.waitForExistence(timeout: 5))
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
        XCTAssertTrue(app.sliders["Luma shift at full saturation"].waitForExistence(timeout: 5))
        choose("Luma vs saturation")
        XCTAssertTrue(app.sliders["Input luma"].waitForExistence(timeout: 5))
        choose("Saturation vs saturation")
        XCTAssertTrue(app.sliders["Input saturation"].waitForExistence(timeout: 5))
        dragInspectorSlider(app.sliders["Saturation scale"], in: app, from: 0.5, to: 0.3)
        app.buttons["Reset curve"].tap()
        choose("Hue vs hue")
        XCTAssertEqual(shift.value as? String, changed)
    }
}
