import UIKit
import XCTest

final class RotoscopeTests: XCTestCase {
    @MainActor
    func testAddAndUndoPeopleCutout() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = .portrait
        defer { device.orientation = original }

        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)

        // Red is a generated video with no people. This checks the controls and the edit history only.
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        if !red.isSelected { red.tap() }
        app.buttons["Effect Controls"].tap()
        let masks = app.buttons["Masks settings"]
        if masks.waitForExistence(timeout: 2) { masks.tap() }

        let addPeople = reveal("roto.addPeople", in: app)
        addPeople.tap()
        let subject = reveal("roto.subject", in: app)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Subject cutout controls"
        shot.lifetime = .keepAlways
        add(shot)

        let feather = app.sliders["Cutout edge feather"]
        XCTAssertTrue(feather.waitForExistence(timeout: 5))
        let before = feather.value as? String
        XCTAssertNotNil(before)
        dragInspectorSlider(feather, in: app, from: 0.06, to: 0.4)
        undoInspectorEdit(app, expecting: "Feather cutout")
        XCTAssertEqual(feather.value as? String, before)
        undoInspectorEdit(app, expecting: "Isolate subject")
        XCTAssertTrue(addPeople.waitForExistence(timeout: 5))
        XCTAssertTrue(subject.waitForNonExistence(timeout: 5))
    }

    @MainActor
    private func reveal(_ id: String, in app: XCUIApplication) -> XCUIElement {
        let button = app.buttons[id]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        let inspector = app.scrollViews.containing(.button, identifier: id).firstMatch
        for _ in 0..<8 where !button.isHittable {
            guard inspector.exists else { break }
            inspector.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(button.isHittable)
        return button
    }
}
