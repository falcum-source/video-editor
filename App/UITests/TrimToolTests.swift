import UIKit
import XCTest

final class TrimToolTests: XCTestCase {
    @MainActor
    func testRippleStartAndSlipWithUndo() {
        continueAfterFailure = false
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["-demo"]
        app.launch()
        let play = app.buttons["editor.play"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: play)
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            return XCTFail("No playable demo project")
        }
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        guard red.waitForExistence(timeout: 5) else { return XCTFail("No first clip") }
        if !red.isSelected { red.tap() }
        let menu = app.buttons["Trim tool"]
        menu.tap()
        let ripple = app.trimCommand("Ripple")
        XCTAssertTrue(ripple.waitForHittable())
        XCTAssertTrue(app.trimCommand("Roll").exists)
        XCTAssertTrue(app.trimCommand("Slip").exists)
        XCTAssertTrue(app.trimCommand("Slide").exists)
        XCTAssertTrue(app.trimCommand("J/L cut").exists)
        capture("Trim tool menu", app)
        ripple.tap()
        XCTAssertEqual(menu.value as? String, "Ripple")
        let start = app.descendants(matching: .any)["timeline.trimStart"]
        XCTAssertTrue(start.waitForExistence(timeout: 4))
        let original = red.frame
        let duration = start.value as? String
        XCTAssertNotNil(duration)
        drag(start, by: 60)
        XCTAssertEqual(red.frame.minX, original.minX, accuracy: 3)
        XCTAssertNotEqual(start.value as? String, duration)
        let shortened = red.frame
        capture("Ripple start", app)

        menu.tap()
        let slip = app.trimCommand("Slip")
        XCTAssertTrue(slip.waitForHittable())
        slip.tap()
        XCTAssertEqual(menu.value as? String, "Slip")
        let grip = app.descendants(matching: .any)["timeline.bodyTrim"]
        XCTAssertTrue(grip.waitForExistence(timeout: 4))
        let source = grip.value as? String
        XCTAssertNotNil(source)
        drag(grip, by: -32)
        XCTAssertNotEqual(grip.value as? String, source)
        XCTAssertEqual(red.frame, shortened)
        capture("Slip clip", app)
        app.buttons["Undo"].tap()
        XCTAssertEqual(grip.value as? String, source)
        app.buttons["Undo"].tap()
        XCTAssertEqual(red.frame, original)
        XCTAssertFalse(app.buttons["Undo"].isEnabled)
        menu.tap()
        let select = app.trimCommand("Select")
        XCTAssertTrue(select.waitForHittable())
        select.tap()
        XCTAssertEqual(menu.value as? String, "Select")
        XCTAssertTrue(app.descendants(matching: .any)["timeline.fadeIn"].waitForExistence(timeout: 4))
    }

    @MainActor
    private func drag(_ handle: XCUIElement, by distance: CGFloat) {
        let grip = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        grip.press(forDuration: 0.1, thenDragTo: grip.withOffset(CGVector(dx: distance, dy: 0)))
    }

    @MainActor
    private func capture(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
