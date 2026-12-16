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
        XCTAssertTrue(clip.waitForExistence(timeout: 5))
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
        XCTAssertTrue(app.scrollViews["editor.effectBrowser"].waitForExistence(timeout: 5))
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
            let standard = XCTAttachment(screenshot: app.screenshot())
            standard.name = "Standard workspace with " + name
            standard.lifetime = .keepAlways
            add(standard)
        }
        app.buttons["Layout"].tap()
        app.descendants(matching: .any)["Show both effects panels"].firstMatch.tap()
        let combine = app.buttons["Combine effects tabs"]
        XCTAssertTrue(combine.waitForExistence(timeout: 4))
        let dockedEdge = quality.frame.maxX
        XCTAssertLessThan(dockedEdge, rightEdge)
        app.buttons["Project"].tap()
        XCTAssertTrue(combine.exists)
        XCTAssertEqual(quality.frame.maxX, dockedEdge, accuracy: 1)
        app.buttons["Effects"].tap()
        XCTAssertEqual(quality.frame.maxX, dockedEdge, accuracy: 1)
        let tile = app.buttons["effect.add.motionBlur"]
        XCTAssertTrue(tile.waitForExistence(timeout: 4))
        XCTAssertGreaterThanOrEqual(tile.frame.height, 44)
        tile.tap()
        let slider = app.sliders["effect.parameter.motionBlur.shutterAngle"]
        XCTAssertTrue(slider.waitForExistence(timeout: 4))
        XCTAssertLessThan(tile.frame.maxX, play.frame.minX)
        XCTAssertLessThan(play.frame.maxX, slider.frame.minX)
        app.buttons["Add Shutter angle keyframe"].tap()
        XCTAssertTrue(app.buttons["Remove Shutter angle keyframe"].waitForExistence(timeout: 4))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Effects, Program and Effect Controls"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Motion blur"].tap()
        XCTAssertFalse(slider.exists)
        let browser = app.scrollViews["editor.effectBrowser"].firstMatch
        for title in ["Gaming", "Presets"] {
            let menu = browser.buttons[title].firstMatch
            XCTAssertTrue(menu.waitForExistence(timeout: 4))
            assertMinimumTouchTarget(menu, name: title)
            XCTAssertGreaterThanOrEqual(menu.frame.minX, browser.frame.minX - 1)
            XCTAssertLessThanOrEqual(menu.frame.maxX, browser.frame.maxX + 1)
        }
        browser.buttons["Gaming"].firstMatch.tap()
        app.buttons["Mirror"].tap()
        let mode = app.buttons["Mode"].firstMatch
        XCTAssertTrue(mode.waitForExistence(timeout: 4))
        mode.tap()
        app.descendants(matching: .any)["Four ways"].firstMatch.tap()
        let gaming = XCTAttachment(screenshot: app.screenshot())
        gaming.name = "Mirror mode choices in the compact inspector"
        gaming.lifetime = .keepAlways
        add(gaming)
        browser.buttons["Presets"].firstMatch.tap()
        app.buttons["Cinematic bars"].tap()
        XCTAssertTrue(app.buttons["effect.remove.letterbox"].waitForExistence(timeout: 4))
        app.buttons["Undo"].tap()
        XCTAssertFalse(app.buttons["effect.remove.letterbox"].exists)
        app.buttons["Combine effects tabs"].tap()
        XCTAssertTrue(app.buttons["Effect Controls"].waitForExistence(timeout: 4))
        app.buttons["Layout"].tap()
        app.descendants(matching: .any)["Show both effects panels"].firstMatch.tap()
        app.buttons["Layout"].tap()
        app.buttons["Arrange panels"].tap()
        app.buttons["Effect Controls panel menu"].tap()
        app.buttons["Restore layout"].tap()
        XCTAssertTrue(controls.waitForExistence(timeout: 4))
        XCTAssertFalse(combine.exists)
        XCTAssertEqual(quality.frame.maxX, rightEdge, accuracy: 1)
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
