import UIKit
import XCTest

final class BeatSnapTests: XCTestCase {
    @MainActor
    func testSnapSwitchOnAudioClip() {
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
        let timeline = app.scrollViews["editor.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        let tone = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Tone,'")).firstMatch
        if !tone.isHittable { timeline.swipeUp() }
        XCTAssertTrue(tone.waitForExistence(timeout: 5))
        tone.tap()
        app.buttons["Effect Controls"].tap()
        let audio = app.buttons["Audio settings"]
        if audio.waitForExistence(timeout: 1) { audio.tap() }

        // The demo uses a continuous tone. Verify the controls without assuming a detected tempo.
        let detect = app.buttons["beats.detect"]
        XCTAssertTrue(detect.waitForExistence(timeout: 5))
        let inspector = app.scrollViews.containing(.button, identifier: "beats.detect").firstMatch
        if !detect.isHittable { inspector.swipeUp(velocity: .slow) }
        let toggle = app.switches["beats.snap"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 3))
        XCTAssertEqual(toggle.value as? String, "0")
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "1")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Snap to music beats"
        shot.lifetime = .keepAlways
        add(shot)
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "0")
        let tools = app.buttons["beats.tools"]
        if !tools.isHittable { inspector.swipeUp(velocity: .slow) }
        tools.tap()
        let tempo = app.sliders["Preferred tempo"]
        XCTAssertTrue(tempo.waitForExistence(timeout: 5))
        tempo.adjust(toNormalizedSliderPosition: 0.5)
        let settings = XCTAttachment(screenshot: app.screenshot())
        settings.name = "Beat cut settings"
        settings.lifetime = .keepAlways
        add(settings)
    }
}
