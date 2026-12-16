import UIKit
import XCTest

final class CopyDragTests: XCTestCase {
    @MainActor
    func testCopyToEmptyTrackAndUndo() {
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
        app.buttons["Trim tool"].tap()
        let command = app.trimCommand("Copy on drag")
        XCTAssertTrue(command.waitForExistence(timeout: 4))
        command.tap()

        // Blue is last on V1. V2 above it is empty for the full three seconds.
        let timeline = app.scrollViews["editor.timeline"]
        let originalClip = app.buttons["Blue, V1"]
        for _ in 0..<4 {
            timeline.swipeLeft(velocity: .fast)
            if originalClip.exists && originalClip.frame.maxX <= timeline.frame.midX + 4 { break }
        }
        XCTAssertTrue(originalClip.waitForExistence(timeout: 4))
        let frame = originalClip.frame.intersection(timeline.frame)
        XCTAssertGreaterThan(frame.width, 48)
        let grip = timeline.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.midX - timeline.frame.minX, dy: frame.midY - timeline.frame.minY))
        let undo = app.buttons["Undo"]
        grip.press(forDuration: 0.6, thenDragTo: grip.withOffset(CGVector(dx: 30, dy: 0)))
        XCTAssertFalse(undo.isEnabled, "An overlap must leave the original intact")

        let up = CGVector(dx: 0, dy: -originalClip.frame.height)
        grip.press(forDuration: 0.6, thenDragTo: grip.withOffset(up))
        let copy = app.buttons["Blue, V2"]
        XCTAssertTrue(copy.waitForExistence(timeout: 4))
        XCTAssertTrue(copy.isSelected)
        XCTAssertEqual(originalClip.frame.minX, copy.frame.minX, accuracy: 3)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Copy above original"
        shot.lifetime = .keepAlways
        add(shot)

        undo.tap()
        XCTAssertTrue(copy.waitForNonExistence(timeout: 4))
        XCTAssertTrue(originalClip.exists)
        XCTAssertFalse(undo.isEnabled)
    }
}
