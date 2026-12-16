import UIKit
import XCTest

final class AutoDuckTests: XCTestCase {
    @MainActor
    func testAutoDuckRequiresTwoTracksAndAddsOneEdit() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let play = app.buttons["editor.play"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: play)
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            return XCTFail("No playable demo project")
        }
        let timeline = app.scrollViews["editor.timeline"]
        let a1 = app.buttons.matching(NSPredicate(format: "label == 'A1 track controls'")).firstMatch
        if !a1.isHittable { timeline.swipeUp() }
        a1.tap()
        let duck = app.buttons["Auto duck"].firstMatch
        XCTAssertTrue(duck.waitForExistence(timeout: 4))
        duck.tap()
        let apply = app.buttons["Apply ducking"].firstMatch
        XCTAssertTrue(apply.waitForExistence(timeout: 4))
        XCTAssertFalse(apply.isEnabled)
        capture("Auto duck needs a second audio track", app)
        app.navigationBars.buttons["Cancel"].tap()

        // Lock the dialogue so the second copy of the demo tone lands on A2.
        a1.tap()
        app.buttons["Lock"].tap()
        let addTrack = app.buttons["Add track"]
        if !addTrack.isHittable { app.scrollViews["editor.tools"].swipeLeft() }
        XCTAssertTrue(addTrack.waitForHittable())
        addTrack.tap()
        app.buttons["Audio track"].tap()
        app.buttons["Show media browser"].tap()
        app.buttons["Project media"].tap()
        let tone = app.buttons["Add Tone at playhead"]
        XCTAssertTrue(tone.waitForExistence(timeout: 5))
        tone.tap()
        app.buttons["Show preview"].tap()
        let a2 = app.buttons.matching(NSPredicate(format: "label == 'A2 track controls'")).firstMatch
        XCTAssertTrue(a2.waitForExistence(timeout: 4))
        if !a2.isHittable { timeline.swipeUp() }
        a2.tap()
        XCTAssertTrue(duck.waitForExistence(timeout: 4))
        duck.tap()
        XCTAssertTrue(apply.waitForExistence(timeout: 4))
        XCTAssertTrue(apply.isEnabled)
        app.sliders["Lower music by"].adjust(toNormalizedSliderPosition: 0.6)
        capture("Auto duck controls", app)
        apply.tap()
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"),
                                              object: app.navigationBars["Auto duck"])
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 30), .completed)
        XCTAssertTrue(app.buttons["Undo"].waitForExistence(timeout: 4))
        app.buttons["Undo"].tap()
        XCTAssertTrue(app.buttons["Redo"].isEnabled)
        XCTAssertTrue(a2.exists)
    }

    @MainActor
    private func capture(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
