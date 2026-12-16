import UIKit
import XCTest

final class MulticamTests: XCTestCase {
    @MainActor
    func testCreateMulticamAndCutToSecondCamera() {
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
        app.buttons["Show media browser"].tap()
        app.buttons["Project media"].tap()
        app.buttons["Create multicam"].tap()
        let create = app.buttons["multicam.create"]
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        XCTAssertFalse(create.isEnabled)
        for label in ["Red", "Green", "Tone"] {
            app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch.tap()
        }
        let place = app.switches["Place at playhead"]
        if !place.isHittable { app.scrollViews.containing(.switch, identifier: "Place at playhead").firstMatch.swipeUp() }
        XCTAssertTrue(place.waitForHittable())
        place.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        XCTAssertEqual(place.value as? String, "1")
        capture("Two cameras and a recorder", app)
        create.tap()
        XCTAssertTrue(create.waitForNonExistence(timeout: 5))
        let cameras = app.buttons["Switch cameras"]
        XCTAssertTrue(cameras.waitForHittable())
        cameras.tap()
        let angle = app.buttons["multicam.angle.1"]
        XCTAssertTrue(angle.waitForHittable())
        angle.tap()
        XCTAssertEqual(angle.value as? String, "On air")
        XCTAssertFalse(app.buttons["multicam.angle.2"].exists)
        app.buttons["multicam.audio"].tap()
        app.buttons["Follow video"].tap()
        capture("Multicam switching", app)
    }

    @MainActor
    private func capture(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
