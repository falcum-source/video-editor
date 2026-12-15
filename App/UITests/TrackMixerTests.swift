import UIKit
import XCTest

final class TrackMixerTests: XCTestCase {
    @MainActor
    func testMixerControlsAndSubmix() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let previous = device.orientation
        device.orientation = .portrait
        defer { device.orientation = previous }

        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        app.buttons["Layout"].tap()
        app.buttons["Audio mixer"].tap()
        let master = app.sliders.matching(identifier: "mixer.Volume").firstMatch
        XCTAssertTrue(master.waitForExistence(timeout: 5))
        master.adjust(toNormalizedSliderPosition: 0.6)
        XCTAssertNotEqual(master.value as? String, "0.0 dB")
        let solo = app.buttons.matching(identifier: "mixer.Solo").firstMatch
        solo.tap()
        XCTAssertEqual(solo.value as? String, "On")
        capture("Track solo and master fader", app)
        solo.tap()
        app.buttons["Add submix"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Submix'")).firstMatch
            .waitForExistence(timeout: 5))
        device.orientation = .landscapeLeft
        capture("Submix routing in landscape", app)
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(master.waitForNonExistence(timeout: 5))
    }

    @MainActor
    private func capture(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
