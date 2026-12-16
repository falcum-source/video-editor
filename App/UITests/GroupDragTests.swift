import UIKit
import XCTest

final class GroupDragTests: XCTestCase {
    @MainActor
    func testEdgeHoldMovesSelectionBeyondViewportAsOneEdit() throws {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = .portrait
        defer { device.orientation = original }
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        let timeline = app.scrollViews["editor.timeline"]
        let red = app.buttons["Red, V1"]
        let tone = app.buttons["Tone, A1"]
        let undo = app.buttons["Undo"]
        let clock = app.staticTexts["editor.timecode"]
        XCTAssertTrue(red.waitForHittable())
        let initial = try XCTUnwrap(clock.value as? String)
        let originalX = red.frame.minX

        app.buttons["timeline.edit"].tap()
        let all = app.buttons["clips.edit.selectAll"]
        XCTAssertTrue(all.waitForHittable())
        all.tap()
        XCTAssertFalse(undo.isEnabled)
        let grip = red.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
        let right = timeline.frame.maxX - 10
        let dx = right - grip.screenPoint.x
        XCTAssertGreaterThan(dx, 6)
        // If only the finger moved the clips, the clock would still read zero.
        grip.press(forDuration: 0.6, thenDragTo: grip.withOffset(CGVector(dx: dx, dy: 0)),
                   withVelocity: .slow, thenHoldForDuration: 0.7)
        XCTAssertTrue(undo.waitForHittable())
        let advanced = try XCTUnwrap(clock.value as? String)
        XCTAssertNotEqual(advanced, initial)
        XCTAssertEqual(red.frame.minX, originalX + dx, accuracy: 5)
        XCTAssertEqual(red.frame.minX, tone.frame.minX, accuracy: 2)
        XCTAssertEqual(clock.value as? String, advanced)

        undo.tap()
        XCTAssertFalse(undo.isEnabled)
        app.buttons["Go to start"].tap()
        XCTAssertEqual(clock.value as? String, initial)
        XCTAssertEqual(red.frame.minX, originalX, accuracy: 2)
        XCTAssertEqual(tone.frame.minX, originalX, accuracy: 2)
    }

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
