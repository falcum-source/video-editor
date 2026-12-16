import UIKit
import XCTest

final class CreativeLookTests: XCTestCase {
    @MainActor
    func testChooseAnimateSwapAndRemoveLook() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            return XCTFail("No playable demo project")
        }
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        if !red.isSelected { red.tap() }

        app.buttons["Effects"].tap()
        let browse = app.scrollViews["editor.effectBrowser"].buttons["Browse looks"].firstMatch
        XCTAssertTrue(browse.waitForExistence(timeout: 3))
        browse.tap()
        let film = app.buttons["Warm film"]
        XCTAssertTrue(film.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Import .cube"].exists)
        capture("Built-in and project looks", in: app)
        film.tap()

        // Applying the first look reveals Effect Controls. Both panels can have a Browse looks button.
        let inspector = app.scrollViews["editor.clipInspector"].firstMatch
        let currentLook = inspector.buttons["Browse looks"].firstMatch
        assertLook("Warm film", on: currentLook)
        let slider = inspector.sliders["Look intensity"].firstMatch
        XCTAssertTrue(slider.waitForExistence(timeout: 5))
        let initialValue = slider.value as? String
        dragInspectorSlider(slider, in: app, from: 1, to: 0.4)
        let reduced = slider.value as? String
        XCTAssertNotEqual(initialValue, reduced)
        inspector.buttons["Add Look intensity keyframe"].firstMatch.tap()
        let removeKey = inspector.buttons["Remove Look intensity keyframe"].firstMatch
        XCTAssertTrue(removeKey.waitForExistence(timeout: 3))
        inspector.buttons["Look intensity keyframe options"].firstMatch.tap()
        app.descendants(matching: .any)["Ease out"].firstMatch.tap()
        capture("Look intensity keyframe", in: app)

        currentLook.tap()
        let night = app.buttons["Cool night"]
        XCTAssertTrue(night.waitForHittable())
        night.tap()
        // The old and new looks share the same intensity and diamond.
        assertLook("Cool night", on: currentLook)
        XCTAssertTrue(removeKey.waitForExistence(timeout: 5))
        XCTAssertEqual(slider.value as? String, reduced)
        inspector.buttons["Remove look"].firstMatch.tap()
        assertLook("None", on: currentLook)
        XCTAssertTrue(slider.waitForNonExistence(timeout: 4))
        undoInspectorEdit(app)
        assertLook("Cool night", on: currentLook)
        XCTAssertTrue(slider.waitForExistence(timeout: 4))
        XCTAssertTrue(removeKey.waitForExistence(timeout: 3))
        XCTAssertEqual(slider.value as? String, reduced)
    }

    @MainActor
    private func assertLook(_ name: String, on button: XCUIElement,
                            file: StaticString = #filePath, line: UInt = #line) {
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND value == %@", name),
                                                 object: button)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed,
                       "Expected \(name), found \(String(describing: button.value))", file: file, line: line)
    }

    @MainActor
    private func capture(_ name: String, in app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
