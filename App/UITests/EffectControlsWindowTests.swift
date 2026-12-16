import UIKit
import XCTest

final class EffectControlsWindowTests: XCTestCase {
    @MainActor
    func testSeparateControlsShareTheEditorsSelection() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let previous = device.orientation
        device.orientation = .portrait
        defer { device.orientation = previous }
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        restoreEditorLayout(app)
        let red = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'editor.clip.' AND label BEGINSWITH 'Red,'"
        )).firstMatch
        XCTAssertTrue(red.waitForHittable())
        if !red.isSelected { red.tap() }
        XCTAssertTrue(red.isSelected)
        app.buttons["Effects"].tap()
        let motion = app.buttons["effect.add.motionBlur"]
        XCTAssertTrue(motion.waitForHittable())
        motion.tap()
        let shutterID = "effect.parameter.motionBlur.shutterAngle"
        XCTAssertTrue(app.sliders[shutterID].appears(within: 5))
        XCTAssertEqual(app.sliders[shutterID].value as? String, "180°")
        // Leave only the detached inspector exposing a shutter slider.
        app.buttons["Timeline"].tap()
        XCTAssertTrue(red.waitForHittable())
        app.buttons["Layout"].tap()
        XCTAssertTrue(app.buttons["Restore layout"].appears(within: 4))
        let open = app.buttons["Open Effect Controls Window"]
        try XCTSkipUnless(open.waitForExistence(timeout: 3), "This environment does not support multiple windows.")
        XCTAssertTrue(open.waitForHittable())
        open.tap()

        let title = app.descendants(matching: .any)["controls.window.title"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertEqual(title.label, "Effect Controls")
        let slider = app.sliders[shutterID]
        XCTAssertTrue(slider.appears(within: 5))
        XCTAssertEqual(slider.value as? String, "180°")
        dragInspectorSlider(slider, in: app, from: 0.25, to: 0.6)
        let edited = try XCTUnwrap(slider.value as? String)
        XCTAssertNotEqual(edited, "180°")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Effect Controls in its own iPad window"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Close controls window"].tap()
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: title)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 10), .completed)

        // The original editor must have both the edit and the same undo history.
        let controls = app.buttons["Effect Controls"]
        XCTAssertTrue(controls.waitForHittable())
        XCTAssertTrue(red.isSelected)
        controls.tap()
        let original = app.sliders[shutterID]
        XCTAssertTrue(original.appears(within: 5))
        XCTAssertEqual(original.value as? String, edited)
        undoInspectorEdit(app, expecting: "Adjust effect")
        XCTAssertEqual(original.value as? String, "180°")
    }
}
