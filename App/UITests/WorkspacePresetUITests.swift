import UIKit
import XCTest

final class WorkspacePresetUITests: XCTestCase {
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
        assertMinimumTouchTarget(close)
        XCTAssertFalse(app.buttons["editor.play"].exists, "The chooser should hide editor controls from VoiceOver")
        let picker = XCTAttachment(screenshot: app.screenshot())
        picker.name = "Workspaces inside the editor"
        picker.lifetime = .keepAlways
        add(picker)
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
        let shot = XCTAttachment(screenshot: app.screenshot())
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
        app.buttons["workspace.confirm"].tap()
        XCTAssertTrue(app.buttons[name].appears(within: 4))
        app.buttons["workspace.Review"].tap()
        XCTAssertTrue(app.buttons["Layout"].waitForHittable())
        XCTAssertFalse(effects.exists)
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
        restoreEditorLayout(app)
    }
}
