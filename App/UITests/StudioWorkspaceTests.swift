import UIKit
import XCTest

final class StudioWorkspaceTests: XCTestCase {
    @MainActor
    func testLandscapeEffectPanels() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            return XCTFail("No playable demo project")
        }
        restoreEditorLayout(app)
        let clip = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'editor.clip.' AND label BEGINSWITH 'Red,'"
        )).firstMatch
        XCTAssertTrue(clip.appears(within: 5))
        if clip.isSelected { clip.tap() }
        XCTAssertFalse(clip.isSelected)
        let quality = app.buttons["Preview quality"].firstMatch
        let play = app.buttons["editor.play"]
        let leftEdge = play.frame.minX
        let rightEdge = quality.frame.maxX
        let controls = app.buttons["Effect Controls"]
        let tabFrame = controls.frame
        let effects = app.buttons["Effects"]
        let origin = effects.frame
        func checkDock() {
            XCTAssertTrue(controls.isHittable)
            XCTAssertEqual(effects.frame.minX, origin.minX, accuracy: 1)
            XCTAssertEqual(effects.frame.width, origin.width, accuracy: 1)
            XCTAssertFalse(app.buttons["Combine effects tabs"].exists)
            XCTAssertEqual(controls.frame.minX, tabFrame.minX, accuracy: 1)
            XCTAssertEqual(controls.frame.width, tabFrame.width, accuracy: 1)
            XCTAssertEqual(play.frame.minX, leftEdge, accuracy: 1)
            XCTAssertEqual(quality.frame.maxX, rightEdge, accuracy: 1)
        }
        // Open Effects before selecting anything, then toggle the timeline clip while
        // the browser is open. Neither selection nor dismissal may split the dock.
        effects.tap()
        XCTAssertTrue(app.scrollViews["editor.effectBrowser"].appears(within: 5))
        checkDock()
        for selected in [true, false, true] {
            clip.tap()
            XCTAssertEqual(clip.isSelected, selected)
            XCTAssertTrue(effects.isSelected)
            checkDock()
        }
        for name in ["Effects", "Effect Controls", "Project"] {
            let tab = app.buttons[name]
            if !tab.isSelected { tab.tap() }
            XCTAssertTrue(tab.isSelected)
            XCTAssertTrue(clip.isSelected)
            checkDock()
            let standard = XCTAttachment(screenshot: app.editorScreenshot())
            standard.name = "Standard workspace with " + name
            standard.lifetime = .keepAlways
            add(standard)
        }
        app.buttons["Layout"].tap()
        app.descendants(matching: .any)["Show both effects panels"].firstMatch.tap()
        let combine = app.buttons["Combine effects tabs"]
        XCTAssertTrue(combine.appears(within: 4))
        let dockedEdge = quality.frame.maxX
        XCTAssertLessThan(dockedEdge, rightEdge)
        app.buttons["Project"].tap()
        XCTAssertTrue(combine.exists)
        XCTAssertEqual(quality.frame.maxX, dockedEdge, accuracy: 1)
        app.buttons["Effects"].tap()
        XCTAssertEqual(quality.frame.maxX, dockedEdge, accuracy: 1)
        let tile = app.buttons["effect.add.motionBlur"]
        XCTAssertTrue(tile.appears(within: 4))
        XCTAssertGreaterThanOrEqual(tile.frame.height, 44)
        tile.tap()
        let slider = app.sliders["effect.parameter.motionBlur.shutterAngle"]
        XCTAssertTrue(slider.appears(within: 4))
        XCTAssertLessThan(tile.frame.maxX, play.frame.minX)
        XCTAssertLessThan(play.frame.maxX, slider.frame.minX)
        app.buttons["Add Shutter angle keyframe"].tap()
        XCTAssertTrue(app.buttons["Remove Shutter angle keyframe"].waitForExistence(timeout: 4))
        let shot = XCTAttachment(screenshot: app.editorScreenshot())
        shot.name = "Effects, Program and Effect Controls"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Motion blur"].tap()
        XCTAssertFalse(slider.exists)
        let browser = app.scrollViews["editor.effectBrowser"].firstMatch
        for title in ["Gaming", "Presets"] {
            let menu = browser.buttons[title].firstMatch
            XCTAssertTrue(menu.appears(within: 4))
            assertMinimumTouchTarget(menu, name: title)
            XCTAssertGreaterThanOrEqual(menu.frame.minX, browser.frame.minX - 1)
            XCTAssertLessThanOrEqual(menu.frame.maxX, browser.frame.maxX + 1)
        }
        browser.buttons["Gaming"].firstMatch.tap()
        app.buttons["Mirror"].tap()
        let mode = app.buttons["Mode"].firstMatch
        XCTAssertTrue(mode.appears(within: 4))
        mode.tap()
        app.descendants(matching: .any)["Four ways"].firstMatch.tap()
        let gaming = XCTAttachment(screenshot: app.editorScreenshot())
        gaming.name = "Mirror mode choices in the compact inspector"
        gaming.lifetime = .keepAlways
        add(gaming)
        browser.buttons["Presets"].firstMatch.tap()
        app.buttons["Cinematic bars"].tap()
        XCTAssertTrue(app.buttons["effect.remove.letterbox"].appears(within: 4))
        app.buttons["Undo"].tap()
        XCTAssertFalse(app.buttons["effect.remove.letterbox"].exists)
        app.buttons["Combine effects tabs"].tap()
        XCTAssertTrue(app.buttons["Effect Controls"].appears(within: 4))
        app.buttons["Layout"].tap()
        app.descendants(matching: .any)["Show both effects panels"].firstMatch.tap()
        app.buttons["Layout"].tap()
        app.buttons["Arrange panels"].tap()
        app.buttons["Effect Controls panel menu"].tap()
        app.buttons["Restore layout"].tap()
        XCTAssertTrue(controls.appears(within: 4))
        XCTAssertFalse(combine.exists)
        XCTAssertEqual(quality.frame.maxX, rightEdge, accuracy: 1)
    }

    @MainActor
    func testStudioSourcesAndStackedEffectTargets() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let previous = device.orientation
        defer { device.orientation = previous }
        device.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        restoreEditorLayout(app)
        app.buttons["Layout"].tap()
        app.buttons["Workspaces"].tap()
        let studio = app.buttons["workspace.Studio"]
        XCTAssertTrue(studio.waitForHittable())
        studio.tap()

        let project = app.buttons["Project media"]
        XCTAssertTrue(project.waitForHittable())
        project.tap()
        let source = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Add Red'")).firstMatch
        XCTAssertTrue(source.waitForHittable())
        XCTAssertLessThanOrEqual(source.frame.maxY, app.buttons["Effects panel menu"].frame.minY)
        XCTAssertTrue(app.buttons["Find project media"].isHittable)
        assertMinimumTouchTarget(source)
        let undo = app.buttons["Undo"]
        XCTAssertFalse(undo.isEnabled)
        let timeline = app.scrollViews["editor.timeline"]
        XCTAssertTrue(timeline.waitForHittable())
        // The ruler is directly above the first track and chooses an unlocked
        // destination automatically, even if this device only shows one row.
        let ruler = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0))
            .withOffset(CGVector(dx: 0, dy: -22))
        source.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.8, thenDragTo: ruler)
        XCTAssertTrue(undo.waitForHittable(), "Dragging project media should add one clip.")
        undo.tap()
        XCTAssertFalse(undo.isEnabled)
        app.buttons["Gallery"].tap()
        XCTAssertTrue(app.buttons["gallery.request"].appears(within: 4))

        let clip = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'editor.clip.' AND label BEGINSWITH 'Red,'"
        )).firstMatch
        XCTAssertTrue(clip.waitForHittable())
        if !clip.isSelected { clip.tap() }
        let panel = app.scrollViews["editor.clipInspector"].firstMatch
        let dragTile = app.buttons["effect.add.motionBlur"]
        XCTAssertTrue(dragTile.waitForHittable())
        XCTAssertTrue(panel.waitForHittable())
        let start = dragTile.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let destination = panel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        start.press(forDuration: 0.8, thenDragTo: destination, withVelocity: .slow, thenHoldForDuration: 0.25)
        XCTAssertTrue(panel.buttons["effect.remove.motionBlur"].waitForHittable())
        XCTAssertTrue(undo.waitForHittable())
        undo.tap()
        XCTAssertFalse(undo.isEnabled, "A drop adds one effect in one undo step.")
        XCTAssertFalse(panel.buttons["effect.remove.motionBlur"].exists)

        // A tile dropped on Green must not go to the selected Red clip.
        let green = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'editor.clip.' AND label BEGINSWITH 'Green,'"
        )).firstMatch
        XCTAssertTrue(green.waitForHittable())
        XCTAssertTrue(clip.isSelected)
        let greenPoint = green.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
        start.press(forDuration: 0.8, thenDragTo: greenPoint, withVelocity: .slow, thenHoldForDuration: 0.25)
        XCTAssertTrue(undo.waitForHittable())
        XCTAssertTrue(clip.isSelected)
        XCTAssertFalse(panel.buttons["effect.remove.motionBlur"].exists)
        greenPoint.tap()
        XCTAssertTrue(panel.buttons["effect.remove.motionBlur"].waitForHittable())
        undo.tap()
        XCTAssertFalse(undo.isEnabled)
        XCTAssertFalse(panel.buttons["effect.remove.motionBlur"].exists)
        if !clip.isSelected { clip.tap() }
        for id in ["motionBlur", "crop"] {
            let tile = app.buttons["effect.add." + id]
            XCTAssertTrue(tile.waitForHittable())
            tile.tap()
            XCTAssertTrue(panel.buttons["effect.remove." + id].appears(within: 4))
        }
        let targets = ["Motion blur", "Move Motion blur", "Motion blur, effect 1", "effect.remove.motionBlur"]
        var frames = [CGRect]()
        for id in targets {
            let button = panel.buttons[id].firstMatch
            XCTAssertTrue(button.waitForHittable(), id)
            assertMinimumTouchTarget(button, name: id)
            XCTAssertGreaterThanOrEqual(button.frame.minX, panel.frame.minX - 1)
            XCTAssertLessThanOrEqual(button.frame.maxX, panel.frame.maxX + 1)
            for other in frames {
                XCTAssertFalse(other.insetBy(dx: 1, dy: 1).intersects(button.frame), id)
            }
            frames.append(button.frame)
        }

        // Browse beside a stack tall enough that the newest effect starts
        // outside the inspector. Only that inspector should move.
        let motion = app.buttons["effect.add.motionBlur"]
        let origin = motion.frame
        let program = app.buttons["editor.play"].frame
        let crop = app.buttons["effect.add.crop"]
        for count in 3...8 {
            crop.tap()
            XCTAssertTrue(panel.buttons["Crop, effect \(count)"].waitForExistence(timeout: 4))
        }
        motion.tap()
        let shutter = panel.sliders["effect.parameter.motionBlur.shutterAngle"].firstMatch
        XCTAssertTrue(shutter.waitForHittable(within: panel.frame))
        XCTAssertTrue(panel.buttons["Motion blur, effect 9"].waitForHittable(within: panel.frame))
        XCTAssertEqual(motion.frame.minY, origin.minY, accuracy: 1)
        XCTAssertEqual(motion.frame.minX, origin.minX, accuracy: 1)
        XCTAssertEqual(app.buttons["editor.play"].frame.midX, program.midX, accuracy: 1)
        restoreEditorLayout(app)
    }

    @MainActor
    func testLegacyPortraitSplitDoesNotAddALandscapeColumn() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let device = XCUIDevice.shared
        let previous = device.orientation
        defer { device.orientation = previous }
        device.orientation = .landscapeLeft
        let app = XCUIApplication()
        // Clear custom docking before simulating an upgrade. Restoring afterwards
        // would erase the very preferences under test.
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        restoreEditorLayout(app)
        app.terminate()
        app.launchArguments += ["-workspace.splitEffects", "YES", "-workspace.dockEffects", "YES"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        app.buttons["Effects"].tap()
        XCTAssertTrue(app.buttons["Effect Controls"].isHittable)
        XCTAssertFalse(app.buttons["Combine effects tabs"].exists)
    }
}
