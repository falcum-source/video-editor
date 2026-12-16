import UIKit
import XCTest

final class BasicColorKeyframeTests: XCTestCase {
    @MainActor
    func testExposureDiamondAndUndo() {
        continueAfterFailure = false
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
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
        app.buttons["Effects"].tap()
        app.buttons["Monochrome"].tap()
        let add = app.buttons["Add Exposure keyframe"]
        let remove = app.buttons["Remove Exposure keyframe"]
        let slider = app.sliders["Exposure"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        assertMinimumTouchTarget(add)
        scrollInspectorTo(add, in: app)
        add.tap()
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Exposure keyframe options"].exists)
        let initial = slider.value as? String
        XCTAssertNotNil(initial)
        dragInspectorSlider(slider, in: app, from: 0.5, to: 0.65)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Exposure at the current keyframe"
        shot.lifetime = .keepAlways
        self.add(shot)
        XCTAssertNotEqual(slider.value as? String, initial)
        undoInspectorEdit(app, expecting: "Adjust Exposure")
        XCTAssertTrue(remove.exists)
        XCTAssertEqual(slider.value as? String, initial)
        scrollInspectorTo(remove, in: app)
        remove.tap()
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Exposure keyframe options"].exists)
    }
}
