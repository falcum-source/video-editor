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

        // The left half still opens the track menu, without touching Sync.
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
}
