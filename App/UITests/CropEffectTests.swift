import UIKit
import XCTest

final class CropEffectTests: XCTestCase {
    @MainActor
    func testCropShortcutAndFiveIndependentKeyframes() {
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
        let crop = app.buttons["effect.add.crop"]
        XCTAssertTrue(crop.waitForHittable())
        assertMinimumTouchTarget(crop)
        crop.tap()
        let inspector = app.scrollViews["editor.clipInspector"].firstMatch
        XCTAssertTrue(inspector.waitForExistence(timeout: 5))
        for (key, title) in [("left", "Left"), ("top", "Top"), ("right", "Right"),
                             ("bottom", "Bottom"), ("feather", "Edge feather")] {
            let slider = app.sliders["effect.parameter.crop.\(key)"]
            XCTAssertTrue(slider.waitForExistence(timeout: 5))
            XCTAssertEqual(slider.value as? String, 0.0.formatted(.percent))
            let diamond = app.buttons["Add \(title) keyframe"]
            XCTAssertTrue(diamond.waitForExistence(timeout: 5))
            for _ in 0..<6 where !diamond.isHittable {
                if diamond.frame.midY < inspector.frame.midY { inspector.swipeDown(velocity: .slow) }
                else { inspector.swipeUp(velocity: .slow) }
            }
            XCTAssertTrue(diamond.waitForHittable())
            diamond.tap()
            XCTAssertTrue(app.buttons["Remove \(title) keyframe"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["\(title) keyframe options"].exists)
        }
        let feather = app.sliders["effect.parameter.crop.feather"]
        dragInspectorSlider(feather, in: app, from: 0, to: 0.4)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Crop edge feather keyframe"
        shot.lifetime = .keepAlways
        add(shot)
        undoInspectorEdit(app)
        XCTAssertEqual(feather.value as? String, 0.0.formatted(.percent))
        undoInspectorEdit(app)
        XCTAssertTrue(app.buttons["Add Edge feather keyframe"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Remove Bottom keyframe"].exists)
    }
}
