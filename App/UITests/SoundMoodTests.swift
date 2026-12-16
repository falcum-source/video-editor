import UIKit
import XCTest

final class SoundMoodTests: XCTestCase {
    @MainActor
    private func openAudio() -> XCUIApplication {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait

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
        let previous = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = previous }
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
    func testChooseMoodAndAdjustAmount() throws {
        let previous = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = previous }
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
        for _ in 0..<4 where !amount.isHittable { inspector.swipeUp(velocity: .slow) }
        XCTAssertTrue(amount.isHittable)
        let before = try XCTUnwrap(amount.value as? String)
        XCTAssertEqual(before, "1")
        // The inspector exposes a decimal amount. Drag the thumb from its
        // full-strength position without relying on a percentage accessibility value.
        let thumb = amount.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
            .withOffset(CGVector(dx: -16, dy: 0))
        let target = amount.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5))
        thumb.press(forDuration: 0.1, thenDragTo: target, withVelocity: .slow, thenHoldForDuration: 0.2)
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND value != %@", before),
                                                object: amount)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 3), .completed)
        let adjusted = try XCTUnwrap(amount.value as? String)
        XCTAssertNotEqual(adjusted, before)
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        XCTAssertEqual(try XCTUnwrap(formatter.number(from: adjusted)).doubleValue, 0.6, accuracy: 0.1)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Underwater sound mood"
        shot.lifetime = .keepAlways
        add(shot)
        let undo = app.buttons["Undo"]
        XCTAssertTrue(app.buttons["Bypass Underwater"].exists)
        XCTAssertTrue(undo.waitForHittable())
        undo.tap()
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND value == %@", before),
                                                 object: amount)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 3), .completed)
        XCTAssertEqual(amount.value as? String, before)
        // A full drag leaves only the insertion beneath it in Undo history.
        XCTAssertTrue(undo.waitForHittable())
        undo.tap()
        XCTAssertTrue(amount.waitForNonExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Bypass Underwater"].exists)
    }
}
