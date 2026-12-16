import UIKit
import XCTest

final class TrackMixerTests: XCTestCase {
    @MainActor
    func testRecordMasterVolumePointsAndClear() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let previous = device.orientation
        device.orientation = .portrait
        defer { device.orientation = previous }

        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        app.buttons["Layout"].tap()
        app.buttons["Audio mixer"].tap()
        let open = app.buttons["mixer.fader.Master.volume"]
        XCTAssertTrue(open.waitForHittable())
        assertMinimumTouchTarget(open)
        XCTAssertFalse(app.buttons["mixer.fader.Master.pan"].exists)
        open.tap()
        let key = app.buttons["mixer.fader.key"]
        XCTAssertTrue(key.waitForHittable())
        key.tap()
        XCTAssertEqual(key.label, "Remove keyframe")
        app.buttons["Next frame"].firstMatch.tap()
        XCTAssertEqual(key.label, "Add keyframe")
        app.sliders["mixer.fader.value"].adjust(toNormalizedSliderPosition: 0.4)
        XCTAssertEqual(key.label, "Remove keyframe")
        capture("Master volume automation", app)
        app.buttons["Clear automation"].tap()
        app.buttons["Clear all keyframes"].tap()
        XCTAssertEqual(key.label, "Add keyframe")
        app.buttons["mixer.fader.done"].tap()
        XCTAssertTrue(open.waitForHittable())
        assertMinimumTouchTarget(open)
        XCTAssertEqual(open.value as? String, "0 keyframes")
    }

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
        XCTAssertTrue(master.waitForHittable())
        XCTAssertEqual(master.value as? String, "0.0 dB")
        let transport = app.buttons["mixer.transport"]
        let header = [transport, app.buttons["mixer.undo"], app.buttons["Add submix"], app.buttons["Done"].firstMatch]
        for item in header { assertMinimumTouchTarget(item, name: item.label) }
        let frames = header.map { $0.frame }
        for (left, right) in zip(frames, frames.dropFirst()) {
            XCTAssertLessThanOrEqual(left.maxX, right.minX + 1)
        }
        XCTAssertGreaterThanOrEqual(master.frame.width, 96)
        transport.tap()
        let playing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Pause'"), object: transport)
        XCTAssertEqual(XCTWaiter.wait(for: [playing], timeout: 5), .completed)
        // Unity gain is five sixths of the way from −60 to +12 dB. Use the thumb
        // itself so the gesture produces intermediate values before release.
        let thumb = master.coordinate(withNormalizedOffset: CGVector(dx: 5.0 / 6, dy: 0.5))
            .withOffset(CGVector(dx: -10, dy: 0))
        let target = master.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5))
        thumb.press(forDuration: 0.1, thenDragTo: target, withVelocity: .slow, thenHoldForDuration: 0.1)
        XCTAssertEqual(transport.label, "Pause", "Adjusting the live mix must leave playback running")
        transport.tap()
        XCTAssertNotEqual(master.value as? String, "0.0 dB")
        let undo = app.buttons["mixer.undo"]
        XCTAssertTrue(undo.waitForHittable())
        undo.tap()
        XCTAssertEqual(master.value as? String, "0.0 dB")
        XCTAssertFalse(undo.isEnabled, "One master fader drag should leave just one undo step")
        let solo = app.buttons.matching(identifier: "mixer.Solo").firstMatch
        solo.tap()
        XCTAssertEqual(solo.value as? String, "On")
        capture("Track solo and restored master fader", app)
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
    func testReorderMasterInsertsAndAnimateCutoff() {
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
        let details = app.buttons["mixer.details.Master"]
        XCTAssertTrue(details.waitForExistence(timeout: 5))
        details.tap()
        let insert = app.buttons["mixer.insert.Master"]
        for title in ["High pass", "Low pass"] {
            insert.tap()
            app.buttons[title].firstMatch.tap()
        }
        let first = app.buttons["mixer.effect.Master.0"]
        let second = app.buttons["mixer.effect.Master.1"]
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        XCTAssertEqual(first.label, "High pass")
        app.buttons["mixer.options.Master.1"].tap()
        app.buttons["Move earlier"].tap()
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Low pass'"), object: first)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 5), .completed)
        XCTAssertEqual(second.label, "High pass")
        capture("Low pass moved before high pass", app)

        app.buttons["mixer.automate.frequency"].tap()
        let key = app.buttons["mixer.automation.key"]
        XCTAssertTrue(key.waitForExistence(timeout: 5))
        key.tap()
        XCTAssertEqual(key.label, "Remove keyframe")
        let time = app.staticTexts["mixer.automation.time"]
        let start = time.label
        app.buttons["Next frame"].firstMatch.tap()
        XCTAssertNotEqual(time.label, start)
        XCTAssertEqual(key.label, "Add keyframe")
        app.sliders["mixer.Value"].adjust(toNormalizedSliderPosition: 0.7)
        XCTAssertEqual(key.label, "Remove keyframe")
        app.buttons["Previous keyframe"].firstMatch.tap()
        XCTAssertEqual(time.label, start)
        let easing = app.buttons["mixer.automation.easing"]
        easing.tap()
        app.buttons["Hold"].firstMatch.tap()
        XCTAssertTrue(easing.label.contains("Hold"))
        capture("Mixer cutoff automation", app)
        app.buttons["Next keyframe"].firstMatch.tap()
        key.tap()
        XCTAssertEqual(key.label, "Add keyframe")
        app.buttons["Stop animating"].tap()
        app.buttons["Remove all keyframes"].tap()
        XCTAssertTrue(easing.waitForNonExistence(timeout: 5))
        let paused = time.label
        app.buttons["Play automation"].tap()
        let advanced = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@", paused), object: time)
        // The frame clock updates independently from the playback controls.
        let locked = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == false"), object: key)
        XCTAssertEqual(XCTWaiter.wait(for: [advanced, locked], timeout: 5), .completed)
        app.buttons["Pause automation"].tap()
        let editable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: key)
        XCTAssertEqual(XCTWaiter.wait(for: [editable], timeout: 5), .completed)
        let jumped = time.label
        app.buttons["Previous frame"].firstMatch.tap()
        let stepped = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@", jumped), object: time)
        XCTAssertEqual(XCTWaiter.wait(for: [stepped], timeout: 5), .completed)
        app.buttons["mixer.automation.done"].tap()
        XCTAssertTrue(key.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testMoodAndVoiceProfileRemainOnTheirInsertThroughMovesAndUndo() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let previous = device.orientation
        device.orientation = .portrait
        defer { device.orientation = previous }

        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        app.buttons["Layout"].tap()
        app.buttons["Audio mixer"].tap()
        let details = app.buttons["mixer.details.Master"]
        XCTAssertTrue(details.waitForHittable())
        details.tap()
        let list = app.scrollViews["mixer.strips"]
        func reveal(_ id: String) -> XCUIElement {
            let item = app.buttons[id]
            XCTAssertTrue(item.appears(within: 5), id)
            for _ in 0..<4 where !item.isHittable {
                if item.frame.midY < list.frame.minY { list.swipeDown(velocity: .slow) }
                else { list.swipeUp(velocity: .slow) }
            }
            XCTAssertTrue(item.waitForHittable(), id)
            return item
        }

        reveal("mixer.insert.Master").tap()
        app.buttons["Enhance voice"].firstMatch.tap()
        let profile = reveal("mixer.microphone.Master")
        profile.tap()
        app.buttons["Headset"].firstMatch.tap()
        XCTAssertEqual(profile.value as? String, "Headset")
        let strength = reveal("mixer.automate.strength")
        assertMinimumTouchTarget(strength)
        capture("Enhance voice on the master", app)

        reveal("mixer.moods.Master").tap()
        let underwater = app.buttons["audio.mood.option.underwater"]
        XCTAssertTrue(underwater.waitForHittable())
        underwater.tap()
        let second = reveal("mixer.effect.Master.1")
        XCTAssertEqual(second.label, "Underwater")
        reveal("mixer.power.Master.1").tap()
        reveal("mixer.mood.change.Master").tap()
        let voices = app.buttons["audio.mood.group.voices"]
        XCTAssertTrue(voices.waitForHittable())
        voices.tap()
        app.buttons["audio.mood.option.slowed"].tap()
        XCTAssertEqual(second.label, "Slowed and dreamy")
        XCTAssertTrue((second.value as? String)?.contains("bypassed") == true)
        reveal("mixer.options.Master.1").tap()
        app.buttons["Move earlier"].tap()
        let first = reveal("mixer.effect.Master.0")
        XCTAssertEqual(first.label, "Slowed and dreamy")
        XCTAssertTrue((first.value as? String)?.contains("bypassed") == true)
        capture("Reordered bypassed mood", app)
        let undo = app.buttons["mixer.undo"]
        undo.tap()
        XCTAssertEqual(second.label, "Slowed and dreamy")
        undo.tap()
        XCTAssertEqual(second.label, "Underwater")
        undo.tap()
        XCTAssertTrue((second.value as? String)?.contains("enabled") == true)
        undo.tap()
        XCTAssertTrue(second.waitForNonExistence(timeout: 3))
        reveal("mixer.effect.Master.0").tap()
        XCTAssertEqual(reveal("mixer.microphone.Master").value as? String, "Headset")
    }

    @MainActor
    private func capture(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
