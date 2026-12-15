import UIKit
import XCTest

final class SoundMoodTests: XCTestCase {
    @MainActor
    private func openAudio() -> XCUIApplication {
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

        return app
    }

    @MainActor
    func testEnhanceVoice() {
        let app = openAudio()
        let button = app.buttons["Enhance voice"]
        XCTAssertTrue(button.waitForExistence(timeout: 3))
        let inspector = app.scrollViews.containing(.button, identifier: "audio.moods").firstMatch
        for _ in 0..<4 where !button.isHittable { inspector.swipeUp(velocity: .slow) }
        button.tap()
        let strength = app.sliders["audio.enhanceVoice.strength"]
        XCTAssertTrue(strength.waitForExistence(timeout: 3))
        if !strength.isHittable { inspector.swipeUp(velocity: .slow) }
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Enhance voice controls"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Undo"].tap()
        XCTAssertFalse(strength.exists)
    }

    @MainActor
    func testChooseMoodAndAdjustAmount() {
        let app = openAudio()
        let menu = app.buttons["audio.moods"]
        XCTAssertTrue(menu.waitForExistence(timeout: 3))
        let inspector = app.scrollViews.containing(.button, identifier: "audio.moods").firstMatch
        for _ in 0..<4 where !menu.isHittable { inspector.swipeUp(velocity: .slow) }
        menu.tap()
        app.buttons["Muffled"].tap()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Underwater'")).firstMatch.tap()
        let amount = app.sliders["audio.mood.amount"]
        XCTAssertTrue(amount.waitForExistence(timeout: 3))
        if !amount.isHittable { inspector.swipeUp(velocity: .slow) }
        let before = amount.value as? String
        amount.adjust(toNormalizedSliderPosition: 0.6)
        XCTAssertNotEqual(amount.value as? String, before)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Underwater sound mood"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Undo"].tap()
        XCTAssertEqual(amount.value as? String, before)
    }
}
