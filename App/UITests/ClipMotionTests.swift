import UIKit
import XCTest

final class ClipMotionTests: XCTestCase {
    @MainActor
    func testResizeAndMoveOnPreview() {
        continueAfterFailure = false
        let orientation = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = orientation }
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            XCTFail("No playable demo project")
            return
        }
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.appears(within: 5))
        if !red.isSelected { red.tap() }
        let preview = app.descendants(matching: .any)["motion.preview"]
        XCTAssertTrue(preview.appears(within: 4))
        let projectFrame = preview.frame
        XCTAssertEqual(projectFrame.width, projectFrame.height * 16 / 9, accuracy: 2)
        XCTAssertGreaterThanOrEqual(projectFrame.minX, app.windows.firstMatch.frame.minX + 5)
        XCTAssertLessThanOrEqual(projectFrame.maxX, app.windows.firstMatch.frame.maxX - 5)
        app.buttons["Effect Controls"].tap()
        let scale = enterScale("60", in: app)
        let start = preview.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 40, dy: 0)))
        // The clip can move and shrink inside the project without moving the export boundary.
        XCTAssertEqual(preview.frame, projectFrame)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Moved clip and motion fields"
        shot.lifetime = .keepAlways
        add(shot)

        app.buttons["Undo"].tap()
        XCTAssertEqual(scale.value as? String, "60")
        app.buttons["Undo"].tap()
        XCTAssertEqual(scale.value as? String, "100")
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(preview.waitForExistence(timeout: 4))
        let wide = XCTAttachment(screenshot: app.screenshot())
        wide.name = "Clip handles in landscape"
        wide.lifetime = .keepAlways
        add(wide)
    }

    @MainActor
    func testScaleEntryInLandscape() {
        checkScaleEntry(split: false)
    }

    @MainActor
    func testScaleEntryWithBothEffectsPanels() {
        checkScaleEntry(split: true)
    }

    @MainActor
    private func checkScaleEntry(split: Bool) {
        continueAfterFailure = false
        let orientation = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = orientation }
        // A full-width landscape iPad uses its independent desktop split.
        XCUIDevice.shared.orientation = split && UIDevice.current.userInterfaceIdiom == .pad ? .portrait : .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-workspace.splitEffects", split ? "YES" : "NO"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForHittable())
        if !red.isSelected { red.tap() }
        app.buttons["Effect Controls"].tap()
        let browser = app.scrollViews["editor.effectBrowser"].firstMatch
        if split {
            XCTAssertTrue(browser.appears(within: 5))
            scrollInspectorTo(app.buttons["Motion settings"], in: app)
        }
        let scale = enterScale(split ? "80" : "75", in: app)
        if split { XCTAssertTrue(browser.appears(within: 5)) }
        undoInspectorEdit(app, expecting: "Scale")
        XCTAssertEqual(scale.value as? String, "100")
    }

    @MainActor
    private func enterScale(_ value: String, in app: XCUIApplication) -> XCUIElement {
        let motion = app.buttons["Motion settings"]
        XCTAssertTrue(motion.waitForHittable())
        motion.tap()
        let scale = app.textFields["Scale value"]
        let inspector = app.scrollViews["editor.clipInspector"].firstMatch
        // A partly clipped field can pass isHittable but miss keyboard focus.
        // Opening Motion should expose both inputs without a test-driven scroll.
        let visible = inspector.frame.intersection(app.frame).insetBy(dx: -0.5, dy: -0.5)
        for control in [scale, app.sliders["Scale"]] {
            XCTAssertTrue(control.waitForHittable(within: visible))
            assertMinimumTouchTarget(control)
            XCTAssertTrue(visible.contains(control.frame))
        }
        scale.tap()
        let apply = app.buttons["Apply Scale"]
        XCTAssertTrue(apply.appears(within: 4))
        scale.typeText(value)
        XCTAssertTrue(apply.waitForHittable())
        assertMinimumTouchTarget(apply)
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists {
            XCTAssertFalse(keyboard.frame.intersects(apply.frame.insetBy(dx: 0.5, dy: 0.5)))
            XCTAssertFalse(keyboard.frame.intersects(scale.frame.insetBy(dx: 0.5, dy: 0.5)))
        }
        let entry = XCTAttachment(screenshot: app.editorScreenshot())
        entry.name = "Scale entry at \(value) percent"
        entry.lifetime = .keepAlways
        add(entry)
        apply.tap()
        XCTAssertEqual(scale.value as? String, value)
        return scale
    }

    @MainActor
    func testCreateDragAndUndoMotionPath() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let orientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = orientation }
        app.launchArguments = ["-demo"]
        app.launch()
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 30))
        if !red.isSelected { red.tap() }
        app.buttons["Effect Controls"].tap()
        app.buttons["Motion settings"].tap()
        let create = app.buttons["Create motion arc"]
        XCTAssertTrue(create.appears(within: 5))
        create.tap()
        let path = app.switches["motion.path"]
        XCTAssertTrue(path.appears(within: 5))
        let preview = app.descendants(matching: .any)["motion.preview"]
        let start = preview.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 15, dy: 35)))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Edited motion path with tangents"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Undo"].tap()
        XCTAssertTrue(path.exists)
        app.buttons["Undo"].tap()
        XCTAssertTrue(create.appears(within: 5))
    }
}
