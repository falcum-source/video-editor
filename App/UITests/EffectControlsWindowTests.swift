import UIKit
import XCTest

final class EffectControlsWindowTests: XCTestCase {
    @MainActor
    func testSeparateControlsShareTheEditorsSelection() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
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
        app.buttons["effect.add.motionBlur"].tap()
        app.buttons["Timeline"].tap()
        app.buttons["Layout"].tap()
        let open = app.buttons["Open Effect Controls Window"]
        try XCTSkipUnless(open.waitForExistence(timeout: 3), "This environment does not support multiple windows.")
        open.tap()

        let title = app.descendants(matching: .any)["controls.window.title"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertEqual(title.label, "Effect Controls")
        let slider = app.sliders["effect.parameter.motionBlur.shutterAngle"].firstMatch
        XCTAssertTrue(slider.waitForExistence(timeout: 5))
        let initialValue = slider.value as? String
        slider.adjust(toNormalizedSliderPosition: 0.6)
        XCTAssertNotEqual(slider.value as? String, initialValue)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Effect Controls in its own iPad window"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Close controls window"].tap()
    }
}
