import UIKit
import XCTest

final class WorkspacePresetUITests: XCTestCase {
    @MainActor
    func testAppliedEffectsWorkspaceKeepsItsTabAcrossRotationAndRelaunch() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let previous = device.orientation
        device.orientation = .landscapeLeft
        defer { device.orientation = previous }
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let play = app.buttons["editor.play"]
        XCTAssertTrue(play.waitForHittable(timeout: 30))
        restoreEditorLayout(app)
        app.buttons["Layout"].tap()
        app.buttons["Workspaces"].tap()
        let preset = app.buttons["workspace.Effects"]
        XCTAssertTrue(preset.waitForHittable())
        preset.tap()
        let combine = app.buttons["Combine effects tabs"]
        let effects = app.buttons["Effects"]
        let home = app.buttons["Back to projects"]
        XCTAssertTrue(combine.waitForHittable())
        XCTAssertTrue(effects.isSelected)
        let initial = combine.frame

        device.orientation = .portrait
        XCTAssertTrue(app.buttons["Timeline"].waitForHittable())
        XCTAssertTrue(effects.isSelected)
        XCTAssertTrue(home.isHittable)
        device.orientation = .landscapeLeft
        XCTAssertTrue(combine.waitForHittable())
        XCTAssertTrue(effects.isSelected)
        app.terminate()
        app.launch()
        XCTAssertTrue(play.waitForHittable(timeout: 30))
        XCTAssertTrue(combine.waitForHittable())
        XCTAssertEqual(combine.frame, initial)
        XCTAssertTrue(effects.isSelected)
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForHittable())
        if !red.isSelected { red.tap() }
        XCTAssertTrue(effects.isSelected)
        XCTAssertTrue(app.buttons["effect.add.motionBlur"].waitForHittable())
        XCTAssertTrue(home.isHittable)
        restoreEditorLayout(app)
    }

    @MainActor
    func testWideToolTabsKeepTheProgramAndTimelineInPlace() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let previous = device.orientation
        device.orientation = .landscapeLeft
        defer { device.orientation = previous }
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        restoreEditorLayout(app)
        XCTAssertTrue(app.buttons["Layout"].waitForHittable())
        app.buttons["Layout"].tap()
        app.buttons["Workspaces"].tap()
        let preset = app.buttons["workspace.Studio Wide"]
        XCTAssertTrue(preset.waitForHittable())
        preset.tap()
        let colour = app.buttons["Colour panel menu"]
        let captions = app.buttons["Captions panel menu"]
        let program = app.buttons["Program panel menu"]
        let sequence = app.buttons["Sequence panel menu"]
        XCTAssertTrue(colour.waitForHittable())
        XCTAssertTrue(captions.waitForHittable())
        XCTAssertTrue(app.buttons["workspace.captions.open"].waitForHittable())
        XCTAssertGreaterThan(colour.frame.minX, program.frame.maxX)
        XCTAssertEqual(colour.frame.midX, captions.frame.midX, accuracy: 1)
        XCTAssertGreaterThan(captions.frame.minY, colour.frame.maxY)
        let clock = app.staticTexts["editor.timecode"]
        XCTAssertTrue(clock.appears(within: 5))
        let position = try XCTUnwrap(clock.value as? String)
        let before = program.frame
        let timeline = sequence.frame
        let shot = XCTAttachment(screenshot: app.editorScreenshot())
        shot.name = "Studio Wide with Colour and Captions"
        shot.lifetime = .keepAlways
        add(shot)

        // A request from a docked tab must use the same compact toolbar
        // presentation as a tap on Auto captions, preserving the workspace.
        app.buttons["workspace.captions.open"].tap()
        let track = app.buttons["captions.track"]
        XCTAssertTrue(track.waitForHittable())
        XCTAssertLessThanOrEqual(track.frame.width, 380)
        let language = app.buttons["Spoken language"]
        XCTAssertTrue(language.waitForHittable(timeout: 10))
        language.tap()
        let dismiss = app.buttons["Close auto captions"]
        XCTAssertTrue(dismiss.waitForHittable())
        assertMinimumTouchTarget(dismiss)
        dismiss.tap()
        XCTAssertTrue(app.buttons["Back to projects"].waitForHittable())
        XCTAssertEqual(program.frame, before)
        XCTAssertEqual(sequence.frame, timeline)

        let closes = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'panel.close.'"))
        for (tab, selected) in [("Source", "Source panel menu"),
                                ("Effect Controls", "Effect Controls panel menu"),
                                ("Audio Track Mixer", "Audio Track Mixer panel menu"),
                                ("Transcript", "Transcript panel menu"),
                                ("Colour", "Colour panel menu"),
                                ("Captions", "Captions panel menu")] {
            let button = app.buttons[tab].firstMatch
            XCTAssertTrue(button.waitForHittable())
            assertMinimumTouchTarget(button, name: tab)
            let tabFrame = button.frame
            button.tap()
            XCTAssertTrue(app.buttons[selected].waitForHittable())
            XCTAssertEqual(button.frame, tabFrame, tab)
            XCTAssertLessThanOrEqual(closes.count, 1)
            let close = app.buttons["panel.close." + tab]
            if tab == "Effect Controls" {
                XCTAssertEqual(closes.count, 0)
            } else if close.exists || app.frame.width >= 1280 {
                XCTAssertTrue(close.waitForHittable())
                assertMinimumTouchTarget(close)
                XCTAssertGreaterThanOrEqual(close.frame.minX, button.frame.maxX - 1)
            }
            XCTAssertEqual(program.frame, before)
            XCTAssertEqual(sequence.frame, timeline)
            XCTAssertEqual(clock.value as? String, position)
            XCTAssertTrue(app.buttons["Back to projects"].isHittable)
            if tab == "Source" {
                let controls = app.buttons["Effect Controls"]
                XCTAssertTrue(controls.waitForHittable())
                XCTAssertLessThanOrEqual(controls.frame.maxX, button.frame.minX + 1)
                XCTAssertEqual(controls.frame.midY, button.frame.midY, accuracy: 1)
                let choose = app.buttons["Choose source"]
                XCTAssertTrue(choose.waitForHittable())
                choose.tap()
                let blue = app.buttons["Choose Blue"]
                XCTAssertTrue(blue.waitForHittable())
                blue.tap()
                let next = app.buttons["Next source frame"]
                XCTAssertTrue(next.waitForHittable())
                XCTAssertEqual(choose.value as? String, "Blue")
                let zoom = app.buttons["Source zoom"]
                XCTAssertTrue(zoom.waitForHittable())
                assertMinimumTouchTarget(zoom)
                zoom.tap()
                let detail = app.buttons["source.zoom.200%"]
                XCTAssertTrue(detail.waitForHittable())
                detail.tap()
                let hand = app.buttons["Inspect source picture"]
                XCTAssertTrue(hand.waitForHittable())
                hand.swipeLeft()
                XCTAssertEqual(zoom.value as? String, "200%")
                XCTAssertEqual(clock.value as? String, position)
                XCTAssertFalse(app.buttons["editor.undo"].isEnabled)

                // Opening a recording from Project should reveal Source, not place it
                // on the timeline or move the Program playhead.
                controls.tap()
                XCTAssertTrue(app.buttons["Effect Controls panel menu"].waitForHittable())
                let project = app.buttons["Project media"]
                XCTAssertTrue(project.waitForHittable())
                if !project.isSelected { project.tap() }
                let open = app.buttons["Open Red in Source"]
                XCTAssertTrue(open.waitForHittable())
                assertMinimumTouchTarget(open)
                open.tap()
                XCTAssertTrue(app.buttons[selected].waitForHittable())
                XCTAssertTrue(next.waitForHittable())
                XCTAssertEqual(choose.value as? String, "Red")
                XCTAssertEqual(zoom.value as? String, "Fit")
                XCTAssertFalse(app.buttons["editor.undo"].isEnabled)
                XCTAssertEqual(clock.value as? String, position)
                next.tap()
                let mark = app.buttons["Mark source In"]
                mark.tap()
                XCTAssertEqual(mark.value as? String, "00:00:00:01")
                XCTAssertTrue(app.buttons["Previous source frame"].isEnabled)
                XCTAssertEqual(clock.value as? String, position)
                XCTAssertEqual(program.frame, before)
                XCTAssertEqual(sequence.frame, timeline)
            }
            if tab == "Transcript" {
                XCTAssertTrue(app.buttons["workspace.transcript.open"].waitForHittable())
                XCTAssertFalse(app.buttons["workspace.captions.open"].exists)
                let pair = XCTAttachment(screenshot: app.editorScreenshot())
                pair.name = "Studio Wide with Mixer and Transcript"
                pair.lifetime = .keepAlways
                add(pair)
            }
        }
        let closeCaptions = app.buttons["panel.close.Captions"]
        if closeCaptions.exists {
            closeCaptions.tap()
        } else {
            captions.tap()
            let action = app.buttons["Close Captions"]
            XCTAssertTrue(action.waitForHittable())
            action.tap()
        }
        XCTAssertTrue(app.buttons["Transcript panel menu"].waitForHittable())
        XCTAssertEqual(closes.count, 0, "The next tab should not inherit the close button")
        XCTAssertEqual(program.frame, before)
        XCTAssertEqual(sequence.frame, timeline)
        restoreEditorLayout(app)
    }

    @MainActor
    func testStudioStackAndRestoreAStoredWorkspace() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let previous = device.orientation
        device.orientation = .landscapeLeft
        defer { device.orientation = previous }
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        restoreEditorLayout(app)

        func choose() {
            let layout = app.buttons["Layout"]
            XCTAssertTrue(layout.waitForHittable())
            layout.tap()
            app.buttons["Workspaces"].tap()
            XCTAssertTrue(app.buttons["workspace.Studio"].waitForHittable())
        }

        choose()
        let close = app.buttons["Close workspaces"]
        XCTAssertTrue(close.waitForHittable())
        let picker = XCTAttachment(screenshot: app.editorScreenshot())
        picker.name = "Workspaces inside the editor"
        picker.lifetime = .keepAlways
        add(picker)
        assertMinimumTouchTarget(close, name: "Close workspaces")
        XCTAssertFalse(app.buttons["editor.play"].exists, "The chooser should hide editor controls from VoiceOver")
        close.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable())
        choose()
        app.buttons["workspace.Studio"].tap()
        let effects = app.buttons["Effects panel menu"]
        let project = app.buttons["Project panel menu"]
        let controls = app.buttons["Effect Controls panel menu"]
        let program = app.buttons["Program panel menu"]
        XCTAssertTrue(effects.waitForHittable())
        XCTAssertTrue(project.waitForHittable())
        XCTAssertGreaterThan(effects.frame.minY, project.frame.maxY)
        XCTAssertEqual(effects.frame.midX, project.frame.midX, accuracy: 1)
        XCTAssertLessThan(project.frame.maxX, controls.frame.minX)
        XCTAssertLessThan(controls.frame.maxX, program.frame.minX)
        let home = app.buttons["Back to projects"]
        XCTAssertTrue(home.isHittable)
        let before = program.frame
        let grip = app.descendants(matching: .any)["Resize stacked panels"].firstMatch
        // The split disappears when both panes are at the header + 44 pt
        // content minimum. Require the grip and a real move whenever there is travel.
        let oldY = effects.frame.minY
        let travel = max(0, oldY - project.frame.minY - 89 - 3)
        if travel > 1 || grip.exists {
            XCTAssertTrue(grip.waitForHittable())
            let start = grip.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -45)))
            if travel > 1 {
                XCTAssertLessThan(effects.frame.minY, oldY - min(15, travel - 1))
            }
        }
        let y = effects.frame.minY
        XCTAssertEqual(program.frame, before)
        let shot = XCTAttachment(screenshot: app.editorScreenshot())
        shot.name = "Studio with Project above Effects"
        shot.lifetime = .keepAlways
        add(shot)

        choose()
        app.buttons["workspace.save"].tap()
        let field = app.textFields["workspace.name"]
        XCTAssertTrue(field.waitForHittable())
        let name = "Test jklc " + String(UUID().uuidString.prefix(6))
        field.tap()
        field.typeText(name)
        XCTAssertEqual(field.value as? String, name)
        let confirm = app.buttons["workspace.confirm"]
        XCTAssertTrue(confirm.waitForHittable())
        assertMinimumTouchTarget(confirm)
        confirm.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.8)).tap()
        XCTAssertTrue(app.buttons[name].appears(within: 4))
        app.buttons["workspace.Review"].tap()
        XCTAssertTrue(app.buttons["Layout"].waitForHittable())
        XCTAssertFalse(effects.exists)

        // Review groups Effects and Sequence in one dock. The last explicit
        // compact tab choice should survive rotation back to that group.
        device.orientation = .portrait
        let timeline = app.buttons["Timeline"]
        XCTAssertTrue(timeline.waitForHittable())
        app.buttons["Effects"].tap()
        XCTAssertTrue(app.buttons["Effects"].isSelected)
        timeline.tap()
        XCTAssertTrue(app.scrollViews["editor.timeline"].appears(within: 4))
        XCTAssertTrue(app.buttons["Back to projects"].isHittable)
        XCTAssertTrue(app.buttons["Auto captions"].isHittable)
        device.orientation = .landscapeLeft
        XCTAssertTrue(app.buttons["Sequence panel menu"].waitForHittable())

        choose()
        XCTAssertTrue(app.buttons[name].waitForHittable())
        app.buttons[name].tap()
        XCTAssertTrue(effects.waitForHittable())
        XCTAssertEqual(effects.frame.minY, y, accuracy: 1)
        XCTAssertEqual(program.frame, before)

        choose()
        app.buttons["Manage " + name].tap()
        app.buttons["Delete"].firstMatch.tap()
        app.alerts.buttons["Delete"].tap()
        XCTAssertFalse(app.buttons[name].exists)
        app.buttons["Close workspaces"].tap()

        // This part of the lower tab used to insert an entire column.
        let from = app.buttons["Effect Controls"]
        let to = app.buttons["Effects"]
        XCTAssertTrue(from.waitForHittable())
        XCTAssertTrue(to.waitForHittable())
        let start = from.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let edge = to.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: edge.withOffset(CGVector(dx: 12, dy: 0)),
                    withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertTrue(from.waitForHittable())
        XCTAssertEqual(from.frame.midY, to.frame.midY, accuracy: 1)
        XCTAssertGreaterThan(from.frame.midY, project.frame.maxY)
        let grouped = program.frame
        to.tap()
        XCTAssertTrue(effects.waitForHittable())
        XCTAssertEqual(program.frame, grouped)
        XCTAssertTrue(home.isHittable)
        restoreEditorLayout(app)
    }
}
