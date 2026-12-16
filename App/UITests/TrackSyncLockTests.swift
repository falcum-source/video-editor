import UIKit
import XCTest

final class TrackSyncLockTests: XCTestCase {
    @MainActor
    func testHeaderToggleHasItsOwnTouchTargetAndUndo() {
        continueAfterFailure = false
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        let header = app.buttons["V1 track controls"]
        let sync = app.buttons["V1 sync lock"]
        XCTAssertTrue(sync.waitForHittable())
        assertMinimumTouchTarget(header)
        assertMinimumTouchTarget(sync)
        XCTAssertTrue(header.frame.intersection(sync.frame).isEmpty)
        XCTAssertEqual(sync.value as? String, "Off")
        sync.tap()
        XCTAssertEqual(sync.value as? String, "On")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Sync lock in the video track header"
        shot.lifetime = .keepAlways
        add(shot)
        undoInspectorEdit(app, expecting: "Sync lock V1")
        XCTAssertEqual(sync.value as? String, "Off")

        // The first control still opens the track menu, without touching Sync.
        let timeline = app.scrollViews["editor.timeline"].firstMatch
        let originalGutter = timeline.frame.minX
        header.tap()
        let lock = app.trimCommand("Lock")
        XCTAssertTrue(lock.waitForHittable())
        lock.tap()
        XCTAssertTrue(header.waitForHittable())
        XCTAssertEqual(header.value as? String, "Locked")
        XCTAssertEqual(sync.value as? String, "Off")
        XCTAssertEqual(timeline.frame.minX, originalGutter, accuracy: 0.5)
        undoInspectorEdit(app, expecting: "Lock")
    }

    @MainActor
    func testWideIPadTrackButtonsShareMenuHistoryAndKeepRulerAligned() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        let header = app.buttons["V1 track controls"]
        let timeline = app.scrollViews["editor.timeline"].firstMatch
        XCTAssertTrue(header.waitForHittable())
        try XCTSkipUnless(timeline.frame.maxX - header.frame.minX >= 1024)
        let start = timeline.frame
        let controls = [header, app.buttons["V1 sync lock"], app.buttons["V1 visibility"], app.buttons["V1 track lock"]]
        for button in controls {
            XCTAssertTrue(button.waitForHittable())
            assertMinimumTouchTarget(button)
        }
        for (left, right) in zip(controls, controls.dropFirst()) {
            XCTAssertLessThanOrEqual(left.frame.maxX, right.frame.minX)
        }
        for (index, state, undo) in [(2, "Hidden", "Hide"), (3, "Locked", "Lock")] {
            controls[index].tap()
            XCTAssertEqual(controls[index].value as? String, state)
            XCTAssertEqual(header.value as? String, state)
            XCTAssertEqual(timeline.frame, start)
            undoInspectorEdit(app, expecting: undo)
        }
        header.tap()
        let compact = app.trimCommand("Compact track headers")
        XCTAssertTrue(compact.waitForHittable())
        compact.tap()
        XCTAssertTrue(controls[2].waitForNonExistence(timeout: 5))
        XCTAssertEqual(timeline.frame.maxX, start.maxX, accuracy: 1)
        XCTAssertEqual(timeline.frame.width, start.width + 82, accuracy: 1)
        header.tap()
        let expand = app.trimCommand("Show track buttons")
        XCTAssertTrue(expand.waitForHittable())
        expand.tap()
        XCTAssertTrue(controls[2].waitForHittable())
        XCTAssertEqual(timeline.frame, start)
        XCTAssertFalse(app.buttons["editor.undo"].isEnabled)
    }
}
