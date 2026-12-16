import UIKit
import XCTest

final class PanelWorkspaceTests: XCTestCase {
    @MainActor
    private func openWorkspace(tab: String, largeText: Bool = false) throws -> XCUIApplication {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launchArguments = ["-demo"]
        if largeText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXL"]
        }
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed, "No playable demo project")
        let layout = app.buttons["Layout"]
        layout.tap()
        app.buttons["Restore layout"].tap()
        let clip = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(clip.appears(within: 5))
        if !clip.isSelected { clip.tap() }
        app.buttons[tab].tap()
        layout.tap()
        app.buttons["Arrange panels"].tap()
        XCTAssertTrue(app.buttons["Project"].appears(within: 4))
        return app
    }

    @MainActor
    func testDividerSurvivesVoiceOverSetupAndHome() throws {
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = try openWorkspace(tab: "Project")
        let grip = app.descendants(matching: .any)["Resize preview"].firstMatch
        XCTAssertTrue(grip.appears(within: 4))
        let home = app.buttons["Back to projects"]
        let original = home.frame
        let sequence = app.buttons["Sequence panel menu"]
        let before = sequence.frame.minY
        let point = grip.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        point.press(forDuration: 0.1, thenDragTo: point.withOffset(CGVector(dx: 0, dy: 44)))
        let resized = sequence.frame.minY
        XCTAssertGreaterThan(resized, before + 20)
        XCTAssertEqual(home.frame, original)
        app.buttons["Voice-over"].tap()
        XCTAssertTrue(app.buttons["Record"].appears(within: 3))
        XCTAssertTrue(home.isEnabled && home.isHittable)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(sequence.appears(within: 4))
        XCTAssertEqual(sequence.frame.minY, resized, accuracy: 1)
        home.tap()
        let demo = app.buttons["Open Demo"]
        XCTAssertTrue(demo.appears(within: 5))
        demo.tap()
        XCTAssertTrue(sequence.appears(within: 5))
        XCTAssertEqual(sequence.frame.minY, resized, accuracy: 1)
        app.buttons["Layout"].tap()
        app.buttons["Restore layout"].tap()
    }

    @MainActor
    func testCustomEffectsTabBecomesCompactFocusWithoutSplitting() throws {
        let app = try openWorkspace(tab: "Project")
        let effects = app.buttons["Effects"]
        XCTAssertTrue(effects.waitForHittable())
        effects.tap()
        XCTAssertTrue(app.buttons["Effects panel menu"].waitForHittable())
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(app.buttons["Timeline"].waitForHittable())
        XCTAssertTrue(effects.isSelected)
        XCTAssertFalse(app.buttons["Effect Controls"].isSelected)
        XCTAssertTrue(app.buttons["effect.add.motionBlur"].appears(within: 4))
        app.buttons["Layout"].tap()
        app.buttons["Restore layout"].tap()
    }

    @MainActor
    func testGroupedEffectsFollowExplicitChoicesAcrossRotation() throws {
        let device = XCUIDevice.shared
        defer { device.orientation = .portrait }
        let app = try openWorkspace(tab: "Project")
        let controls = app.buttons["Effect Controls"]
        let effects = app.buttons["Effects"]
        let timeline = app.buttons["Timeline"]
        let menu = app.buttons["Effect Controls panel menu"]
        XCTAssertTrue(menu.waitForHittable())
        menu.tap()
        app.buttons["Move to Left"].tap()
        XCTAssertTrue(controls.waitForHittable())

        // Moving a panel into a group alone must not override compact focus.
        device.orientation = .portrait
        XCTAssertTrue(timeline.waitForHittable())
        XCTAssertTrue(timeline.isSelected)
        effects.tap()
        device.orientation = .landscapeLeft
        XCTAssertTrue(app.buttons["Effects panel menu"].waitForHittable())
        XCTAssertTrue(effects.isSelected)
        let program = app.buttons["Program panel menu"]
        let edge = program.frame.minX
        let tile = app.buttons["effect.add.motionBlur"]
        XCTAssertTrue(tile.appears(within: 4))
        tile.tap()
        XCTAssertTrue(menu.waitForHittable())
        XCTAssertTrue(controls.isSelected)
        XCTAssertEqual(program.frame.minX, edge, accuracy: 1)

        device.orientation = .portrait
        XCTAssertTrue(timeline.waitForHittable())
        XCTAssertTrue(controls.isSelected)
        XCTAssertFalse(effects.isSelected)
        XCTAssertTrue(app.sliders["effect.parameter.motionBlur.shutterAngle"].appears(within: 4))
        device.orientation = .landscapeLeft
        XCTAssertTrue(menu.waitForHittable())
        XCTAssertEqual(program.frame.minX, edge, accuracy: 1)
        menu.tap()
        app.buttons["Restore layout"].tap()
    }

    @MainActor
    func testCompactViewerAndGroupedProgramFollowExplicitChoicesAtLargeText() throws {
        let device = XCUIDevice.shared
        defer { device.orientation = .portrait }
        let app = try openWorkspace(tab: "Project", largeText: true)
        let project = app.buttons["Project"]
        let program = app.buttons["Program"]
        let home = app.buttons["Back to projects"]
        app.buttons["Project panel menu"].tap()
        app.buttons["Move to Centre"].tap()
        XCTAssertTrue(program.waitForHittable())
        XCTAssertTrue(project.isSelected)

        device.orientation = .portrait
        let browser = app.buttons["Show media browser"]
        XCTAssertTrue(browser.waitForHittable())
        browser.tap()
        let preview = app.buttons["Show preview"]
        XCTAssertTrue(preview.waitForHittable())
        preview.tap()
        XCTAssertTrue(browser.waitForHittable())
        XCTAssertTrue(home.isHittable)

        device.orientation = .landscapeLeft
        XCTAssertTrue(app.buttons["Program panel menu"].waitForHittable())
        XCTAssertTrue(program.isSelected)
        for control in [program, project, home] {
            XCTAssertTrue(control.waitForHittable())
            assertMinimumTouchTarget(control)
        }
        project.tap()
        XCTAssertTrue(project.isSelected)
        device.orientation = .portrait
        XCTAssertTrue(preview.waitForHittable())
        XCTAssertTrue(home.isHittable)
        app.buttons["Layout"].tap()
        app.buttons["Restore layout"].tap()
    }

    @MainActor
    func testArrangeGroupFloatAndRestore() throws {
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = try openWorkspace(tab: "Effects")
        let controls = app.buttons["Effect Controls"]
        let effects = app.buttons["Effects"]
        XCTAssertTrue(controls.appears(within: 4))
        XCTAssertGreaterThan(controls.frame.minX, effects.frame.maxX)
        app.buttons["Effect Controls panel menu"].tap()
        app.buttons["Move to Left"].tap()
        XCTAssertTrue(controls.isSelected)
        XCTAssertEqual(effects.frame.midY, controls.frame.midY, accuracy: 3)
        let menu = app.buttons["Effect Controls panel menu"]
        let revealed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            controls.isHittable && menu.exists && controls.frame.maxX <= menu.frame.minX + 1
        }, object: controls)
        XCTAssertEqual(XCTWaiter.wait(for: [revealed], timeout: 4), .completed)
        // Every tab keeps a full drag target and stays visible without scrolling.
        let tabs = [app.buttons["Project"], effects, controls]
        let frames = tabs.map { $0.frame }
        for tab in tabs {
            XCTAssertTrue(tab.waitForHittable())
            assertMinimumTouchTarget(tab)
            XCTAssertLessThanOrEqual(tab.frame.maxX, menu.frame.minX + 1)
        }
        XCTAssertLessThanOrEqual(frames[0].maxX, frames[1].minX + 1)
        XCTAssertLessThanOrEqual(frames[1].maxX, frames[2].minX + 1)
        effects.tap()
        XCTAssertTrue(effects.isSelected)
        XCTAssertEqual(tabs.map { $0.frame }, frames)
        controls.tap()
        XCTAssertTrue(controls.isSelected)
        XCTAssertEqual(tabs.map { $0.frame }, frames)
        menu.tap()
        app.buttons["Float Effect Controls"].tap()
        let dock = app.buttons["Dock Effect Controls"]
        XCTAssertTrue(dock.appears(within: 3))
        let title = app.descendants(matching: .any)["Move floating Effect Controls"].firstMatch
        let point = title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let originalX = dock.frame.midX
        point.press(forDuration: 0.1, thenDragTo: point.withOffset(CGVector(dx: -120, dy: 50)))
        XCTAssertLessThan(dock.frame.midX, originalX - 40)
        let shot = XCTAttachment(screenshot: app.editorScreenshot())
        shot.name = "Floating Effect Controls over the timeline workspace"
        shot.lifetime = .keepAlways
        add(shot)
        dock.tap()
        XCTAssertTrue(controls.appears(within: 3))
        app.buttons["Effect Controls panel menu"].tap()
        app.buttons["Restore layout"].tap()
        XCTAssertFalse(app.buttons["Project panel menu"].exists)
        XCTAssertTrue(app.buttons["Layout"].exists)
    }

    @MainActor
    func testInsertEffectsBetweenColumnsAndRows() throws {
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = try openWorkspace(tab: "Effects")
        let effects = app.buttons["Effects"]
        let menu = app.buttons["Effects panel menu"]
        let controls = app.buttons["Effect Controls panel menu"]
        let sequence = app.buttons["Sequence panel menu"]
        func dragEffects(to destination: XCUICoordinate) {
            let start = effects.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.1, thenDragTo: destination, withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        func capture(_ name: String) {
            let shot = XCTAttachment(screenshot: app.editorScreenshot())
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
        }

        // Aim at the gap itself, clear of the header where a drop would group tabs.
        let edge = menu.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
        dragEffects(to: edge.withOffset(CGVector(dx: 1, dy: 100)))
        let project = app.buttons["Project panel menu"]
        let program = app.buttons["Program panel menu"]
        XCTAssertTrue(project.appears(within: 3))
        XCTAssertLessThan(project.frame.maxX, effects.frame.minX)
        XCTAssertLessThan(menu.frame.maxX, program.frame.minX)
        XCTAssertLessThan(program.frame.maxX, controls.frame.minX)
        XCTAssertEqual(effects.frame.midY, controls.frame.midY, accuracy: 3)
        // Scrolling Zoom or Link must never start the drag that moves a panel.
        for name in ["Program", "Sequence"] {
            let grip = app.descendants(matching: .any)["Move " + name].firstMatch
            let tools = app.scrollViews["panel.tools." + name].firstMatch
            let options = app.buttons[name + " panel menu"]
            XCTAssertTrue(grip.appears(within: 4), name)
            XCTAssertTrue(tools.appears(within: 4), name)
            assertMinimumTouchTarget(grip, name: name + " drag handle")
            assertMinimumTouchTarget(tools, name: name + " tools")
            XCTAssertLessThanOrEqual(grip.frame.maxX, tools.frame.minX + 1)
            XCTAssertLessThanOrEqual(tools.frame.maxX, options.frame.minX + 1)
        }
        XCTAssertTrue(app.buttons["Fit sequence"].waitForHittable())
        XCTAssertTrue(app.buttons["Preview quality"].waitForHittable())
        capture("Effects between Project and Program")

        let window = app.windows.firstMatch
        let top = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
        dragEffects(to: top.withOffset(CGVector(dx: 0, dy: sequence.frame.minY - window.frame.minY - 1)))
        XCTAssertGreaterThan(menu.frame.minY, controls.frame.maxY)
        XCTAssertLessThan(menu.frame.maxY, sequence.frame.minY)
        XCTAssertGreaterThan(controls.frame.minX, program.frame.maxX)
        XCTAssertEqual(menu.frame.maxX, controls.frame.maxX, accuracy: 3)
        capture("Effects in a separate row above Sequence")

        let rows = [controls, menu, sequence]
        let positions = rows.map { $0.frame.minY }
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(sequence.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Back to projects"].waitForHittable())
        XCUIDevice.shared.orientation = .landscapeLeft
        for (row, originalY) in zip(rows, positions) {
            XCTAssertTrue(row.waitForHittable())
            XCTAssertEqual(row.frame.minY, originalY, accuracy: 1)
        }
        menu.tap()
        app.buttons["Restore layout"].tap()
    }

    @MainActor
    func testMoveAndResizeTwoPanelsThenGroupTheirTabs() throws {
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = try openWorkspace(tab: "Project")
        let elements = app.descendants(matching: .any)
        let centre = CGVector(dx: 0.5, dy: 0.5)
        func drag(_ label: String, dx: CGFloat, dy: CGFloat) {
            let grip = elements[label].firstMatch
            XCTAssertTrue(grip.waitForExistence(timeout: 3), label)
            let start = grip.coordinate(withNormalizedOffset: centre)
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: dx, dy: dy)))
        }

        app.buttons["Project panel menu"].tap()
        app.buttons["Float Project"].tap()
        let project = app.buttons["Dock Project"]
        XCTAssertTrue(project.appears(within: 3))
        let original = project.frame
        drag("Move floating Project", dx: 36, dy: 80)
        XCTAssertGreaterThan(project.frame.midY, original.midY + 40)
        let corner = elements["Resize floating Project"].firstMatch
        let previous = corner.frame
        drag("Resize floating Project", dx: -42, dy: -60)
        XCTAssertLessThan(corner.frame.midX, previous.midX - 20)
        XCTAssertLessThan(corner.frame.midY, previous.midY - 30)

        app.buttons["Effect Controls panel menu"].tap()
        app.buttons["Float Effect Controls"].tap()
        let controls = app.buttons["Dock Effect Controls"]
        XCTAssertTrue(controls.appears(within: 3))
        let before = controls.frame
        let stationary = project.frame
        drag("Move floating Effect Controls", dx: -44, dy: 66)
        XCTAssertLessThan(controls.frame.midX, before.midX - 20)
        XCTAssertEqual(project.frame, stationary)
        let moved = controls.frame
        let home = app.buttons["Back to projects"]
        XCTAssertTrue(home.isHittable)
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(app.buttons["Timeline"].waitForHittable())
        XCTAssertTrue(home.isHittable)
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(controls.waitForHittable())
        XCTAssertTrue(project.waitForHittable())
        XCTAssertEqual(controls.frame, moved)
        XCTAssertEqual(project.frame, stationary)
        XCTAssertTrue(home.isHittable)
        let shot = XCTAttachment(screenshot: app.editorScreenshot())
        shot.name = "Project and Effect Controls floating independently"
        shot.lifetime = .keepAlways
        add(shot)

        controls.tap()
        XCTAssertTrue(project.exists)
        project.tap()
        let tab = app.buttons["Effect Controls"]
        let target = app.buttons["Project"]
        XCTAssertTrue(target.appears(within: 3))
        XCTAssertGreaterThan(tab.frame.minX, app.windows.firstMatch.frame.midX)
        tab.coordinate(withNormalizedOffset: centre).press(
            forDuration: 0.1, thenDragTo: target.coordinate(withNormalizedOffset: centre),
            withVelocity: .slow, thenHoldForDuration: 0.3
        )
        let menu = app.buttons["Effect Controls panel menu"]
        XCTAssertTrue(tab.isSelected)
        XCTAssertLessThan(menu.frame.maxX, app.windows.firstMatch.frame.midX)
        menu.tap()
        app.buttons["Restore layout"].tap()
    }
}
