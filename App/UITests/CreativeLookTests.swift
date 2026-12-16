import UIKit
import XCTest

final class CreativeLookTests: XCTestCase {
    @MainActor
    func testChooseAnimateSwapAndRemoveLook() {
        continueAfterFailure = false
        let app = XCUIApplication()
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
        let browse = app.buttons["Browse looks"].firstMatch
        XCTAssertTrue(browse.waitForExistence(timeout: 3))
        browse.tap()
        let film = app.buttons["Warm film"]
        XCTAssertTrue(film.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Import .cube"].exists)
        capture("Built-in and project looks", in: app)
        film.tap()

        let slider = app.sliders["Look intensity"].firstMatch
        XCTAssertTrue(slider.waitForExistence(timeout: 5))
        let initialValue = slider.value as? String
        dragInspectorSlider(slider, in: app, from: 1, to: 0.4)
        let reduced = slider.value as? String
        XCTAssertNotEqual(initialValue, reduced)
        app.buttons["Add Look intensity keyframe"].firstMatch.tap()
        let removeKey = app.buttons["Remove Look intensity keyframe"].firstMatch
        XCTAssertTrue(removeKey.waitForExistence(timeout: 3))
        app.buttons["Look intensity keyframe options"].firstMatch.tap()
        app.descendants(matching: .any)["Ease out"].firstMatch.tap()
        capture("Look intensity keyframe", in: app)

        browse.tap()
        let night = app.buttons["Cool night"]
        XCTAssertTrue(night.waitForExistence(timeout: 3))
        night.tap()
        XCTAssertTrue(removeKey.waitForExistence(timeout: 5))
        XCTAssertEqual(slider.value as? String, reduced)
        app.buttons["Remove look"].firstMatch.tap()
        XCTAssertTrue(slider.waitForNonExistence(timeout: 4))
        undoInspectorEdit(app)
        XCTAssertTrue(slider.waitForExistence(timeout: 4))
        XCTAssertEqual(browse.value as? String, "Cool night")
        XCTAssertTrue(removeKey.waitForExistence(timeout: 3))
        XCTAssertEqual(slider.value as? String, reduced)
    }

    @MainActor
    private func capture(_ name: String, in app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
