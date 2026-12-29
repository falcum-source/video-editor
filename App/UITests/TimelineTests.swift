import UIKit
import XCTest

final class TimelineTests: XCTestCase {
    @MainActor
    func testTapOneFrameSplitUnderTrimGripWithoutLosingThePan() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let before = device.orientation
        device.orientation = .portrait
        defer { device.orientation = before }
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        let red = app.buttons["Red, V1"]
        XCTAssertTrue(red.waitForHittable())
        if !red.isSelected { red.tap() }
        let original = app.buttons[red.identifier]
        XCTAssertTrue(original.isSelected)
        app.staticTexts["editor.timecode"].tap()
        let input = app.textFields["locator.input"]
        XCTAssertTrue(input.waitForHittable())
        input.tap()
        input.typeText("229")
        app.buttons["locator.go"].tap()
        XCTAssertTrue(input.waitForNonExistence(timeout: 5))
        app.buttons["Split at playhead"].tap()
        let tail = app.buttons.matching(NSPredicate(format: "label == 'Red, V1' AND identifier != %@",
                                                   original.identifier)).firstMatch
        XCTAssertTrue(tail.appears(within: 5))
        XCTAssertTrue(original.isSelected)
        let trim = app.descendants(matching: .any)["timeline.trimEnd"]
        XCTAssertTrue(trim.waitForHittable())
        let value = trim.value as? String
        let point = trim.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: tail.frame.midX - trim.frame.minX, dy: trim.frame.height / 2))
        XCTAssertTrue(trim.frame.contains(point.screenPoint))
        XCTAssertTrue(tail.frame.contains(point.screenPoint))
        point.press(forDuration: 0.1, thenDragTo: point.withOffset(CGVector(dx: -32, dy: 0)))
        XCTAssertTrue(original.isSelected)
        XCTAssertNotEqual(trim.value as? String, value)
        app.buttons["editor.undo"].tap()
        XCTAssertEqual(trim.value as? String, value)
        point.tap()
        XCTAssertTrue(tail.isSelected)
        XCTAssertFalse(original.isSelected)
    }

    @MainActor
    func testDistantCollisionStillStopsASelectedRun() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let before = device.orientation
        device.orientation = .portrait
        defer { device.orientation = before }
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        let timeline = app.scrollViews["editor.timeline"]
        let red = app.buttons["Red, V1"]
        let green = app.buttons["Green, V1"]
        let blue = app.buttons["Blue, V1"]
        let undo = app.buttons["editor.undo"]

        // Centre the first cut so both sides are tappable on a small phone.
        app.staticTexts["editor.timecode"].tap()
        let input = app.textFields["locator.input"]
        XCTAssertTrue(input.waitForHittable())
        input.tap()
        input.typeText("300")
        app.buttons["locator.go"].tap()
        XCTAssertTrue(input.waitForNonExistence(timeout: 5))
        app.buttons["timeline.multiselect"].tap()
        for clip in [red, green] where !clip.isSelected {
            let frame = clip.frame.intersection(timeline.frame)
            XCTAssertGreaterThan(frame.width, 44)
            timeline.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: frame.midX - timeline.frame.minX, dy: frame.midY - timeline.frame.minY)).tap()
        }
        XCTAssertTrue(red.isSelected && green.isSelected)
        app.buttons["Go to start"].tap()
        if timeline.frame.width > 840 { timeline.pinch(withScale: 2, velocity: 1.2) }
        XCTAssertFalse(blue.exists && !blue.frame.intersection(timeline.frame).isEmpty)

        // Only Green would run into Blue. The entire edit must be rejected.
        let origin = red.frame.minX
        let grip = timeline.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: timeline.frame.width * 0.58, dy: red.frame.midY - timeline.frame.minY))
        let target = grip.withOffset(CGVector(dx: 30, dy: 0))
        grip.press(forDuration: 0.6, thenDragTo: target)
        XCTAssertEqual(red.frame.minX, origin, accuracy: 2)
        XCTAssertFalse(undo.isEnabled)

        // With Blue included the very same gesture now has room.
        app.buttons["timeline.edit"].tap()
        app.buttons["clips.edit.selectAll"].tap()
        grip.press(forDuration: 0.6, thenDragTo: target)
        XCTAssertTrue(undo.waitForHittable())
        XCTAssertGreaterThan(red.frame.minX, origin + 12)
        undo.tap()
        XCTAssertEqual(red.frame.minX, origin, accuracy: 2)
        XCTAssertFalse(undo.isEnabled)
    }

    @MainActor
    func testDemoTimeline() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let play = app.buttons["editor.play"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: play)
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            XCTFail("No playable demo project")
            return
        }
        let timeline = app.scrollViews["editor.timeline"]
        XCTAssertTrue(timeline.appears(within: 5))
        let clip = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'editor.clip.' AND label BEGINSWITH 'Red'")).firstMatch
        XCTAssertTrue(clip.appears(within: 3))
        if !clip.isSelected { clip.tap() }
        XCTAssertTrue(clip.isSelected)

        let fade = app.descendants(matching: .any)["timeline.fadeIn"]
        XCTAssertTrue(fade.appears(within: 3))
        let fadeReading = fade.value as? String
        XCTAssertNotNil(fadeReading)
        let start = fade.frame.midX
        let grip = fade.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        grip.press(forDuration: 0.1, thenDragTo: grip.withOffset(CGVector(dx: 48, dy: 0)))
        XCTAssertGreaterThan(fade.frame.midX, start + 20)
        XCTAssertNotEqual(fade.value as? String, fadeReading)
        XCTAssertTrue(play.isEnabled)
        XCTAssertTrue(app.buttons["Trim tool"].isEnabled)
        XCTAssertTrue(app.buttons["Undo"].isEnabled)
        let faded = XCTAttachment(screenshot: app.screenshot())
        faded.name = "Fade in"
        faded.lifetime = .keepAlways
        add(faded)
        app.buttons["Undo"].tap()
        XCTAssertEqual(fade.frame.midX, start, accuracy: 2)
        XCTAssertEqual(fade.value as? String, fadeReading)
        XCTAssertFalse(app.buttons["Undo"].isEnabled)

        let handle = app.descendants(matching: .any)["timeline.trimStart"]
        XCTAssertTrue(handle.appears(within: 3))
        let handleReading = handle.value as? String
        XCTAssertNotNil(handleReading)
        let original = handle.frame.midX
        let edge = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        edge.press(forDuration: 0.1, thenDragTo: edge.withOffset(CGVector(dx: 48, dy: 0)))
        XCTAssertGreaterThan(handle.frame.midX, original + 20)
        XCTAssertNotEqual(handle.value as? String, handleReading)
        for label in ["Back to projects", "Split at playhead", "timeline.multiselect"] {
            XCTAssertTrue(app.buttons[label].isEnabled, "\(label) stayed disabled after the trim")
        }
        let trimmed = XCTAttachment(screenshot: app.screenshot())
        trimmed.name = "Trimmed start"
        trimmed.lifetime = .keepAlways
        add(trimmed)
        let cut = handle.frame.midX
        let header = app.buttons.matching(NSPredicate(format: "label == 'V1 track controls'")).firstMatch
        XCTAssertTrue(header.waitForHittable())
        header.tap()
        let close = app.trimCommand("Close gaps on V1")
        guard close.waitForHittable() else {
            return XCTFail("V1 has a leading gap after trim. Expected the enabled Close gaps command. \(app.debugDescription)")
        }
        let menu = XCTAttachment(screenshot: app.screenshot())
        menu.name = "Close gaps on the video track"
        menu.lifetime = .keepAlways
        add(menu)
        close.tap()
        XCTAssertEqual(handle.frame.midX, original, accuracy: 2)
        XCTAssertEqual(handle.value as? String, handleReading)
        app.buttons["Undo"].tap()
        XCTAssertEqual(handle.frame.midX, cut, accuracy: 2)
        app.buttons["Undo"].tap()
        XCTAssertEqual(handle.frame.midX, original, accuracy: 2)
        XCTAssertEqual(handle.value as? String, handleReading)
        XCTAssertFalse(app.buttons["Undo"].isEnabled)

        let clock = app.staticTexts["editor.timecode"]
        let initial = "00:00:00:00"
        XCTAssertEqual(clock.value as? String, initial)
        let from = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.1))
        let to = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.57, dy: 0.1))
        // Lift with momentum. A jump must stay put after the flick, including
        // when tapping the same destination again sends no new clock event.
        from.press(forDuration: 0.1, thenDragTo: to, withVelocity: .fast, thenHoldForDuration: 0)
        let changed = NSPredicate(format: "value != nil AND value != %@", initial)
        let fast = XCTNSPredicateExpectation(predicate: changed, object: clock)
        XCTAssertEqual(XCTWaiter.wait(for: [fast], timeout: 5), .completed)
        XCTAssertEqual(play.label, "Play")
        app.buttons["Go to start"].tap()
        let reset = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", initial), object: clock)
        XCTAssertEqual(XCTWaiter.wait(for: [reset], timeout: 5), .completed)
        app.buttons["Go to start"].tap()
        let drift = XCTNSPredicateExpectation(predicate: changed, object: clock)
        drift.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [drift], timeout: 1), .completed)
        XCTAssertEqual(clip.frame.minX, timeline.frame.midX, accuracy: 2)

        from.press(forDuration: 0.1, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.3)
        let moved = XCTNSPredicateExpectation(predicate: changed, object: clock)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 5), .completed)
        let scrubbed = clock.value as? String
        timeline.pinch(withScale: 1.7, velocity: 1.2)
        XCTAssertEqual(clock.value as? String, scrubbed)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Timeline after scrubbing and zooming"
        shot.lifetime = .keepAlways
        add(shot)

        for action in ["Zoom out timeline", "Zoom in timeline", "Fit sequence"] {
            if !app.buttons[action].exists {
                app.buttons["Layout"].tap()
                app.buttons["Timeline zoom"].tap()
            }
            app.buttons[action].tap()
            XCTAssertEqual(clock.value as? String, scrubbed)
            XCTAssertFalse(app.buttons["Undo"].isEnabled)
        }
        let last = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Blue,'")).firstMatch
        XCTAssertTrue(last.appears(within: 3))
        XCTAssertLessThanOrEqual(last.frame.maxX, timeline.frame.maxX + 1)
        let fit = XCTAttachment(screenshot: app.screenshot())
        fit.name = "Full sequence at the same playhead time"
        fit.lifetime = .keepAlways
        add(fit)
    }
}
