import UIKit
import XCTest

final class GroupDragTests: XCTestCase {
    @MainActor
    func testMoveSelectionAndTrimGroup() throws {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = .portrait
        defer { device.orientation = original }

        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        let edit = app.buttons["timeline.edit"]
        try XCTSkipUnless(edit.waitForExistence(timeout: 3), "Requires the Edit clips menu")
        let red = app.buttons["Red, V1"]
        let tone = app.buttons["Tone, A1"]
        XCTAssertTrue(red.waitForExistence(timeout: 3))
        XCTAssertTrue(tone.waitForExistence(timeout: 3))
        let start = red.frame.minX
        let undo = app.buttons["Undo"]

        edit.tap()
        app.buttons["clips.edit.selectAll"].tap()
        let grip = red.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
        // An invalid release on an audio lane must roll back even after crossing a valid gap.
        grip.press(forDuration: 0.6, thenDragTo: grip.withOffset(CGVector(dx: 36, dy: tone.frame.midY - red.frame.midY)))
        XCTAssertEqual(red.frame.minX, start, accuracy: 2)
        XCTAssertEqual(tone.frame.minX, start, accuracy: 2)
        XCTAssertFalse(undo.isEnabled)
        grip.press(forDuration: 0.6, thenDragTo: grip.withOffset(CGVector(dx: 48, dy: 0)))
        XCTAssertGreaterThan(red.frame.minX, start + 20)
        XCTAssertEqual(red.frame.minX, tone.frame.minX, accuracy: 2)
        undo.tap()
        XCTAssertEqual(red.frame.minX, start, accuracy: 2)
        XCTAssertEqual(tone.frame.minX, start, accuracy: 2)
        XCTAssertFalse(undo.isEnabled)

        edit.tap()
        app.buttons["clips.edit.group"].tap()
        let edge = app.descendants(matching: .any)["timeline.trimStart"]
        XCTAssertTrue(edge.waitForExistence(timeout: 3))
        let handle = edge.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        handle.press(forDuration: 0.1, thenDragTo: handle.withOffset(CGVector(dx: 48, dy: 0)))
        XCTAssertGreaterThan(red.frame.minX, start + 20)
        XCTAssertEqual(red.frame.minX, tone.frame.minX, accuracy: 2)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Trimmed video and sound group"
        shot.lifetime = .keepAlways
        add(shot)
        undo.tap()
        XCTAssertEqual(red.frame.minX, start, accuracy: 2)
        XCTAssertEqual(tone.frame.minX, start, accuracy: 2)
    }
}
