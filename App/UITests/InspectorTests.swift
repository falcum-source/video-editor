import UIKit
import XCTest

final class InspectorTests: XCTestCase {
    @MainActor
    func testClipControlsAndDuplicate() {
        continueAfterFailure = false
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        restoreEditorLayout(app)
        let red = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'editor.clip.' AND label BEGINSWITH 'Red,'"
        )).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        if !red.isSelected { red.tap() }
        app.buttons["Effect Controls"].tap()
        let motion = app.buttons["Motion settings"]
        XCTAssertTrue(motion.waitForExistence(timeout: 3))
        XCTAssertFalse(app.sliders["Scale"].exists)
        XCTAssertFalse(app.buttons["Clip speed"].exists)
        XCTAssertFalse(app.buttons["Add mask"].exists)
        let compact = XCTAttachment(screenshot: app.screenshot())
        compact.name = "No effects, collapsed inspector"
        compact.lifetime = .keepAlways
        add(compact)
        app.buttons["Timing settings"].tap()
        XCTAssertTrue(app.buttons["Clip speed"].waitForExistence(timeout: 3))
        motion.tap()
        XCTAssertFalse(app.buttons["Clip speed"].exists)
        XCTAssertTrue(app.sliders["Horizontal position"].exists)
        XCTAssertTrue(app.sliders["Vertical position"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Video clip inspector"
        shot.lifetime = .keepAlways
        add(shot)

        app.buttons["Effects"].tap()
        app.buttons["Monochrome"].tap()
        let reset = app.buttons["colour.reset.saturation"]
        let contrast = app.buttons["colour.reset.contrast"]
        scrollInspectorTo(reset, in: app)
        XCTAssertEqual(reset.label, "Reset Saturation")
        XCTAssertTrue(reset.isEnabled)
        let colour = XCTAttachment(screenshot: app.screenshot())
        colour.name = "Colour controls after Monochrome"
        colour.lifetime = .keepAlways
        add(colour)
        reset.tap()
        let disabled = NSPredicate(format: "exists == true AND enabled == false")
        let saturationReset = XCTNSPredicateExpectation(predicate: disabled, object: reset)
        XCTAssertEqual(XCTWaiter.wait(for: [saturationReset], timeout: 4), .completed)
        XCTAssertFalse(reset.isEnabled)
        XCTAssertEqual(contrast.label, "Reset Contrast")
        XCTAssertTrue(contrast.isEnabled)
        let resetAll = app.buttons["Reset all colour"]
        scrollInspectorTo(resetAll, in: app)
        resetAll.tap()
        let contrastReset = XCTNSPredicateExpectation(predicate: disabled, object: contrast)
        XCTAssertEqual(XCTWaiter.wait(for: [contrastReset], timeout: 4), .completed)
        XCTAssertFalse(contrast.isEnabled)

        app.revealClipActions()
        let duplicate = app.buttons["Duplicate clip"]
        scrollInspectorTo(duplicate, in: app)
        let actions = XCTAttachment(screenshot: app.screenshot())
        actions.name = "Clip actions in their own section"
        actions.lifetime = .keepAlways
        add(actions)
        duplicate.tap()
        undoInspectorEdit(app, expecting: "Duplicate clip")
    }
}
