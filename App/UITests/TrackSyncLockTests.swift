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
    }
}
