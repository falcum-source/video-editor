import UIKit
import XCTest

final class AutoToneUITests: XCTestCase {
    @MainActor
    func testAutoToneKeepsMonochromeAndUndoesTogether() {
        continueAfterFailure = false
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        let red = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'editor.clip.' AND label BEGINSWITH 'Red,'"
        )).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        if !red.isSelected { red.tap() }
        app.buttons["Effects"].tap()
        app.buttons["Monochrome"].tap()
        let button = app.buttons["Auto tone"]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        let inspector = app.scrollViews["editor.clipInspector"].firstMatch
        for _ in 0..<5 where !button.isHittable {
            if button.frame.midY > inspector.frame.midY { inspector.swipeUp(velocity: .slow) }
            else { inspector.swipeDown(velocity: .slow) }
        }
        XCTAssertTrue(button.waitForHittable())
        assertMinimumTouchTarget(button)
        XCTAssertEqual(button.value as? String, "At playhead")
        let contrast = app.sliders["Contrast"].firstMatch
        let saturation = app.sliders["Saturation"].firstMatch
        let before = contrast.value as? String
        let mono = saturation.value as? String
        XCTAssertNotNil(before)
        XCTAssertNotNil(mono)
        button.tap()
        let undo = app.buttons["editor.undo"]
        let applied = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'Auto tone'"), object: undo)
        XCTAssertEqual(XCTWaiter.wait(for: [applied], timeout: 12), .completed)
        XCTAssertNotEqual(contrast.value as? String, before)
        XCTAssertEqual(saturation.value as? String, mono)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Auto tone from the original frame"
        shot.lifetime = .keepAlways
        add(shot)
        undoInspectorEdit(app, expecting: "Auto tone")
        XCTAssertEqual(contrast.value as? String, before)
        XCTAssertEqual(saturation.value as? String, mono)
    }
}
