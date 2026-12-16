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
        XCTAssertTrue(timeline.appears(within: 5))
        let tone = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Tone,'")).firstMatch
        if !tone.isHittable { timeline.swipeUp() }
        XCTAssertTrue(tone.appears(within: 5))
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
        XCTAssertTrue(button.appears(within: 3))
        let inspector = app.scrollViews.containing(.button, identifier: "audio.moods").firstMatch
        for _ in 0..<4 where !button.isHittable { inspector.swipeUp(velocity: .slow) }
        button.tap()
        let strength = app.sliders["audio.enhanceVoice.strength"]
        XCTAssertTrue(strength.appears(within: 3))
        if !strength.isHittable { inspector.swipeUp(velocity: .slow) }
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Enhance voice controls"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Undo"].tap()
        XCTAssertFalse(strength.exists)
    }

    @MainActor
    func testBrowseEveryGroupBypassAndUndo() {
        let previous = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = previous }
        let app = openAudio()
        let inspector = app.scrollViews.containing(.button, identifier: "audio.moods").firstMatch
        func reveal(_ id: String) -> XCUIElement {
            let button = app.buttons[id]
            XCTAssertTrue(button.appears(within: 3))
            for _ in 0..<6 where !button.isHittable { inspector.swipeUp(velocity: .slow) }
            XCTAssertTrue(button.waitForHittable())
            assertMinimumTouchTarget(button, name: id)
            return button
        }
        reveal("audio.moods").tap()
        let groups = [
            ("muffled", ["behindWall", "nextRoom", "underwater", "muffled", "earRinging"]),
            ("devices", ["phoneCall", "walkieTalkie", "megaphone", "carRadio", "smallSpeaker"]),
            ("places", ["farAway", "helmet", "smallRoom", "bigHall", "cave", "stadium"]),
            ("voices", ["slowed", "chipmunk", "deepVoice", "robot", "alien", "monster"])
        ]
        for (group, choices) in groups {
            let tab = app.buttons["audio.mood.group." + group]
            XCTAssertTrue(tab.waitForHittable())
            assertMinimumTouchTarget(tab, name: group)
            tab.tap()
            for id in choices {
                let choice = app.buttons["audio.mood.option." + id]
                XCTAssertTrue(choice.appears(within: 3), id)
                XCTAssertTrue(choice.isEnabled, id)
                XCTAssertFalse(choice.label.isEmpty)
            }
        }
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Voice moods and descriptions"
        shot.lifetime = .keepAlways
        add(shot)
        let list = app.scrollViews["audio.mood.choices"]
        let last = app.buttons["audio.mood.option.monster"]
        if !last.isHittable { list.swipeUp(velocity: .slow) }
        XCTAssertTrue(last.waitForHittable())
        assertMinimumTouchTarget(last)
        last.tap()
        let bypass = reveal("Bypass Monster")
        bypass.tap()
        XCTAssertTrue(app.buttons["Enable Monster"].appears(within: 3))
        app.buttons["Undo"].tap()
        XCTAssertTrue(bypass.appears(within: 3))
        reveal("audio.mood.change").tap()
        let original = app.buttons["audio.mood.option.monster"]
        XCTAssertTrue(original.appears(within: 3))
        XCTAssertFalse(original.isEnabled)
        let alternate = app.buttons["audio.mood.option.slowed"]
        XCTAssertTrue(alternate.waitForHittable())
        alternate.tap()
        XCTAssertTrue(app.buttons["Bypass Slowed and dreamy"].appears(within: 3))
        app.buttons["Undo"].tap()
        XCTAssertTrue(bypass.appears(within: 3))
    }

    @MainActor
    func testChooseMoodAndAdjustAmount() throws {
        let previous = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = previous }
        let app = openAudio()
        let menu = app.buttons["audio.moods"]
        XCTAssertTrue(menu.appears(within: 3))
        let inspector = app.scrollViews.containing(.button, identifier: "audio.moods").firstMatch
        for _ in 0..<4 where !menu.isHittable { inspector.swipeUp(velocity: .slow) }
        menu.tap()
        let underwater = app.buttons["audio.mood.option.underwater"]
        XCTAssertTrue(underwater.waitForHittable())
        underwater.tap()
        let amount = app.sliders["audio.mood.amount"]
        XCTAssertTrue(amount.appears(within: 3))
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
