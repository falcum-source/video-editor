import UIKit
import XCTest

final class TransportRangeTests: XCTestCase {
    @MainActor
    func testWideTabletStepsAndTimelineActions() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let before = device.orientation
        device.orientation = .landscapeLeft
        defer { device.orientation = before }
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryM"]
        app.launch()
        let play = app.buttons["editor.play"]
        XCTAssertTrue(play.waitForHittable(timeout: 30))
        restoreEditorLayout(app)
        let timeline = app.scrollViews["editor.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        let trim = app.buttons["Trim tool"]
        let marker = app.buttons["Add marker"]
        XCTAssertTrue(trim.waitForHittable())
        XCTAssertTrue(marker.waitForHittable())
        let width = timeline.frame.width + trim.frame.width + marker.frame.width
        try XCTSkipUnless(width >= 1130, "Requires a wide iPad timeline")
        let split = app.buttons["Split at playhead"]
        let export = app.buttons["Export video"]
        XCTAssertTrue(export.waitForHittable())
        for name in ["Add media", "timeline.edit", "Voice-over", "Fit sequence", "Export video"] {
            let item = app.buttons[name]
            XCTAssertTrue(item.isHittable, name)
            assertMinimumTouchTarget(item, name: name)
            XCTAssertEqual(item.frame.midY, split.frame.midY, accuracy: 1, name)
        }
        let select = app.buttons["timeline.tool.Select"]
        let ripple = app.buttons["timeline.tool.Ripple"]
        XCTAssertTrue(select.waitForHittable())
        XCTAssertTrue(select.isSelected)
        for (index, name) in ["Select", "J/L cut", "Ripple", "Roll", "Slip", "Slide"].enumerated() {
            let button = app.buttons["timeline.tool." + name]
            XCTAssertTrue(button.isHittable, name)
            assertMinimumTouchTarget(button, name: name)
            XCTAssertEqual(button.frame.midX, select.frame.midX + CGFloat(index * 44), accuracy: 1)
        }
        ripple.tap()
        XCTAssertTrue(ripple.isSelected)
        XCTAssertEqual(trim.value as? String, "Ripple")
        trim.tap()
        let selectMode = app.trimCommand("Select")
        XCTAssertTrue(selectMode.waitForHittable())
        selectMode.tap()
        XCTAssertTrue(select.isSelected)
        XCTAssertFalse(ripple.isSelected)
        let controls = ["Go to start", "Previous edit", "Step back one frame", "editor.play",
                        "Step forward one frame", "Next edit", "Go to end"]
        for (index, title) in controls.enumerated() {
            let button = app.buttons[title]
            XCTAssertTrue(button.waitForHittable(), title)
            assertMinimumTouchTarget(button, name: title)
            XCTAssertEqual(button.frame.midX, play.frame.midX + CGFloat(index - 3) * 44, accuracy: 1, title)
        }
        let clock = app.staticTexts["editor.timecode"]
        app.buttons["Go to start"].tap()
        app.buttons["Step forward one frame"].tap()
        let one = NSPredicate(format: "value == '00:00:00:01'")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: one, object: clock)], timeout: 4), .completed)
        let fixed = export.frame
        let clip = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'editor.clip.' AND label BEGINSWITH 'Red,'"
        )).firstMatch
        XCTAssertTrue(clip.waitForHittable())
        if clip.isSelected { clip.tap() }
        XCTAssertFalse(clip.isSelected)
        XCTAssertEqual(export.frame, fixed)
        clip.tap()
        XCTAssertTrue(clip.isSelected)
        XCTAssertEqual(export.frame, fixed)
        let shot = XCTAttachment(screenshot: app.editorScreenshot())
        shot.name = "Wide iPad transport and single-row timeline tools"
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    func testLocateFromClockKeepsDraftUntilGoAndSupportsOffsets() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let before = device.orientation
        device.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        defer { device.orientation = before }

        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryM"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        let clock = app.staticTexts["editor.timecode"]
        let field = app.textFields["locator.input"]
        let go = app.buttons["locator.go"]
        func open() {
            XCTAssertTrue(clock.waitForHittable())
            clock.tap()
            XCTAssertTrue(field.waitForHittable())
        }
        func expect(_ value: String) {
            let match = NSPredicate(format: "value == %@", value)
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: match, object: clock)],
                                          timeout: 5), .completed)
        }
        app.buttons["Go to start"].tap()
        let splitButton = app.buttons["Split at playhead"]
        XCTAssertTrue(splitButton.waitForHittable())
        splitButton.tap()
        let boundary = app.staticTexts.matching(NSPredicate(
            format: "identifier == 'editor.splitHint' AND label CONTAINS 'inside a clip'"
        )).firstMatch
        XCTAssertTrue(boundary.appears(within: 4))
        let guidance = XCTAttachment(screenshot: app.editorScreenshot())
        guidance.name = "Split guidance at the first frame"
        guidance.lifetime = .keepAlways
        add(guidance)
        XCTAssertFalse(app.buttons["editor.undo"].isEnabled)
        open()
        field.tap()
        field.typeText("99")
        XCTAssertFalse(go.isEnabled)
        app.buttons["locator.cancel"].tap()
        expect("00:00:00:00")

        open()
        field.tap()
        field.typeText("102")
        let more = app.buttons["Add one frame"]
        XCTAssertTrue(more.waitForHittable())
        more.tap()
        XCTAssertEqual(field.value as? String, "00:00:01:03")
        XCTAssertTrue(go.waitForHittable())
        let shot = XCTAttachment(screenshot: app.editorScreenshot())
        shot.name = "Go to Time at an exact frame"
        shot.lifetime = .keepAlways
        add(shot)
        go.tap()
        expect("00:00:01:03")

        open()
        app.buttons["Frames"].tap()
        field.tap()
        field.typeText("-2\n")
        expect("00:00:01:01")

        guard UIDevice.current.userInterfaceIdiom == .phone, app.windows.firstMatch.frame.width >= 375 else { return }
        let play = app.buttons["editor.play"]
        let back = app.buttons["Step back one frame"]
        let forward = app.buttons["Step forward one frame"]
        let undo = app.buttons["editor.undo"]
        let controls = [app.buttons["Marks and shuttle"], app.buttons["Go to start"],
                        back, play, forward, undo, app.buttons["editor.redo"]]
        var edge = clock.frame.maxX
        for control in controls {
            XCTAssertTrue(control.exists)
            assertMinimumTouchTarget(control)
            XCTAssertGreaterThanOrEqual(control.frame.minX, edge - 1)
            edge = control.frame.maxX
        }
        XCTAssertLessThanOrEqual(edge, app.windows.firstMatch.frame.maxX + 1)
        XCTAssertTrue(back.waitForHittable())
        back.tap()
        back.tap()
        expect("00:00:00:29")
        XCTAssertTrue(forward.waitForHittable())
        forward.tap()
        expect("00:00:01:00")
        XCTAssertFalse(undo.isEnabled)
        let red = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'editor.clip.' AND label BEGINSWITH 'Red,'"
        ))
        let first = red.firstMatch
        XCTAssertTrue(first.waitForHittable())
        if !first.isSelected { first.tap() }
        XCTAssertTrue(first.isSelected)
        let track = app.buttons["V1 track controls"]
        track.tap()
        let lock = app.trimCommand("Lock")
        XCTAssertTrue(lock.waitForHittable())
        lock.tap()
        XCTAssertTrue(splitButton.waitForHittable())
        splitButton.tap()
        let locked = app.staticTexts.matching(NSPredicate(
            format: "identifier == 'editor.splitHint' AND label CONTAINS 'Unlock V1'"
        )).firstMatch
        XCTAssertTrue(locked.appears(within: 4))
        undoInspectorEdit(app, expecting: "Lock")
        XCTAssertFalse(undo.isEnabled)

        splitButton.tap()
        XCTAssertTrue(red.element(boundBy: 1).appears(within: 5))
        XCTAssertFalse(app.staticTexts["editor.splitHint"].exists)
        let split = XCTAttachment(screenshot: app.editorScreenshot())
        split.name = "iPhone frame controls and split at one second"
        split.lifetime = .keepAlways
        add(split)
        undoInspectorEdit(app, expecting: "Split")
        XCTAssertTrue(red.element(boundBy: 1).waitForNonExistence(timeout: 5))
        XCTAssertEqual(red.count, 1)
    }

    @MainActor
    func testFrameInclusiveOutAndNavigation() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let before = device.orientation
        device.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        defer { device.orientation = before }
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let panel = app.buttons["Marks and shuttle"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: panel)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        app.buttons["Go to start"].tap()
        panel.tap()
        let markIn = app.buttons["Mark In"]
        XCTAssertTrue(markIn.waitForExistence(timeout: 5))
        markIn.tap()
        app.buttons["Step Forward One Frame"].tap()
        app.buttons["Mark Out"].tap()
        let first = app.buttons["Go to In"]
        let end = app.buttons["Go to Out"]
        XCTAssertEqual(first.value as? String, "00:00:00:00")
        XCTAssertEqual(end.value as? String, "00:00:00:02")
        let shot = XCTAttachment(screenshot: app.editorScreenshot())
        shot.name = "Frame stepping and timeline marks"
        shot.lifetime = .keepAlways
        add(shot)

        first.tap()
        let clock = app.staticTexts["shuttle.time"]
        let zero = NSPredicate(format: "label == '00:00:00:00'")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: zero, object: clock)], timeout: 4), .completed)
        app.buttons["Next Edit Point"].tap()
        XCTAssertNotEqual(clock.label, "00:00:00:00")
        app.buttons["Previous Edit Point"].tap()
        XCTAssertTrue(app.buttons["Shuttle Backward"].exists)
        app.buttons["Shuttle Forward"].tap()
        app.buttons["Stop"].tap()
        app.buttons["Clear In and Out"].tap()
        XCTAssertFalse(first.isEnabled)
        XCTAssertFalse(end.isEnabled)
        app.buttons["Close"].tap()
        let undo = app.buttons["editor.undo"]
        XCTAssertTrue(undo.waitForHittable())
        undo.tap()
        XCTAssertEqual(panel.value as? String, "Marked")
    }
}
