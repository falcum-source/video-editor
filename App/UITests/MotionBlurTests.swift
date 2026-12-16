import XCTest

final class MotionBlurTests: XCTestCase {
    @MainActor
    func testMotionBlurInEffectControls() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            XCTFail("No playable demo project")
            return
        }
        restoreEditorLayout(app)
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        if !red.isSelected { red.tap() }
        app.buttons["Effects"].tap()

        let addEffect = app.buttons["effect.add.motionBlur"]
        XCTAssertTrue(addEffect.waitForExistence(timeout: 3))
        let first = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'effect.add.'")).firstMatch
        XCTAssertEqual(first.identifier, addEffect.identifier)
        addEffect.tap()
        let shutter = app.sliders["effect.parameter.motionBlur.shutterAngle"]
        let quality = app.sliders["effect.parameter.motionBlur.quality"]
        XCTAssertTrue(shutter.waitForExistence(timeout: 3))
        XCTAssertTrue(quality.exists)
        XCTAssertEqual(shutter.value as? String, "180°")
        XCTAssertEqual(quality.value as? String, "2")
        dragInspectorSlider(quality, in: app, from: 0.5, to: 0.9)
        XCTAssertEqual(quality.value as? String, "3")
        XCTAssertTrue(app.staticTexts["Optical flow at half resolution"].exists)

        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Motion blur controls"
        shot.lifetime = .keepAlways
        add(shot)
        undoInspectorEdit(app, expecting: "Adjust effect")
        XCTAssertTrue(app.staticTexts["Optical flow at quarter resolution"].waitForExistence(timeout: 4))
        XCTAssertEqual(quality.value as? String, "2")
    }
}
