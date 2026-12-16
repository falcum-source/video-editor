import UIKit
import XCTest

final class MaskTests: XCTestCase {
    @MainActor
    func testBlendAndAnimateMask() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            XCTFail("No playable demo project")
            return
        }
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        if !red.isSelected { red.tap() }
        app.buttons["Effect Controls"].tap()
        app.buttons["Masks settings"].tap()
        app.buttons["Blend mode"].tap()
        app.descendants(matching: .any)["Screen"].firstMatch.tap()
        app.buttons["Add mask"].tap()
        app.buttons["Ellipse"].tap()
        let preview = app.descendants(matching: .any)["mask.preview"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        let origin = preview.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        origin.press(forDuration: 0.1, thenDragTo: origin.withOffset(CGVector(dx: 40, dy: 12)))
        capture("Ellipse positioned in preview", app)
        let addKey = app.buttons["Add Mask Position X keyframe"]
        XCTAssertTrue(addKey.waitForExistence(timeout: 3))
        addKey.tap()
        XCTAssertTrue(app.buttons["Remove Mask Position X keyframe"].waitForExistence(timeout: 3))
        app.switches["Invert mask"].tap()
        capture("Inverted mask and keyframe", app)
        let featherKey = app.buttons["Add Mask Feather keyframe"]
        scrollInspectorTo(featherKey, in: app)
        assertMinimumTouchTarget(featherKey)
        featherKey.tap()
        let removeKey = app.buttons["Remove Mask Feather keyframe"]
        XCTAssertTrue(removeKey.waitForExistence(timeout: 5))
        for (name, start) in [("Mask Feather", CGFloat(0.04)), ("Mask Rotation", CGFloat(0.5))] {
            let slider = app.sliders[name]
            XCTAssertTrue(slider.waitForExistence(timeout: 5))
            let before = slider.value as? String
            XCTAssertNotNil(before)
            dragInspectorSlider(slider, in: app, from: start, to: 0.7)
            undoInspectorEdit(app, expecting: "Adjust mask")
            XCTAssertEqual(slider.value as? String, before)
            XCTAssertTrue(removeKey.exists, "Undo should preserve the existing feather keyframe")
        }
        let remove = app.buttons["Remove Ellipse 1 mask"]
        scrollInspectorTo(remove, in: app)
        remove.tap()
        XCTAssertFalse(preview.exists)
        undoInspectorEdit(app, expecting: "Remove mask")
        XCTAssertTrue(app.buttons["Ellipse 1 mask"].waitForExistence(timeout: 3))
    }

    @MainActor
    private func capture(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
