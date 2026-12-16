import UIKit
import XCTest

final class PreviewQualityTests: XCTestCase {
    @MainActor
    func testQualityPersistsAndStatsFollowTheViewer() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        let originalOrientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = originalOrientation }
        app.launch()
        let preview = app.buttons["Preview quality"].firstMatch
        guard preview.waitForExistence(timeout: 30) else {
            return XCTFail("No preview quality menu")
        }
        guard let original = preview.value as? String, !original.isEmpty else {
            return XCTFail("Could not read the current preview quality")
        }
        let choice = original == "Half" ? "Quarter" : "Half"
        preview.tap()
        let option = app.buttons[choice].firstMatch
        guard option.waitForExistence(timeout: 4) else {
            return XCTFail("No quality choices")
        }
        let menu = XCTAttachment(screenshot: app.screenshot())
        menu.name = "Preview quality choices"
        menu.lifetime = .keepAlways
        add(menu)
        option.tap()
        let changed = NSPredicate(format: "value == %@", choice)
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: changed, object: preview)],
                                     timeout: 4), .completed)

        app.terminate()
        app.launch()
        XCTAssertTrue(preview.waitForExistence(timeout: 30))
        XCTAssertEqual(preview.value as? String, choice)

        // Restore the existing preference while the Program header is guaranteed to be visible.
        preview.tap()
        let restore = app.buttons[original].firstMatch
        guard restore.waitForExistence(timeout: 4) else { return XCTFail("No original quality option") }
        restore.tap()
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", original),
                                                 object: preview)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 4), .completed)
        preview.tap()
        let stats = app.buttons["Show playback stats"].firstMatch
        XCTAssertTrue(stats.waitForExistence(timeout: 4))
        stats.tap()
        let play = app.buttons["editor.play"]
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: play)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 30), .completed)
        play.tap()
        let overlay = app.staticTexts["preview.stats"].firstMatch
        // The demo timeline runs at 30 fps. Actual throughput varies with the simulator.
        let reading = NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@ AND label CONTAINS %@",
                                  "target 30 frames per second", "slowest", "Dropped frames")
        let measured = XCTNSPredicateExpectation(predicate: reading, object: overlay)
        XCTAssertEqual(XCTWaiter.wait(for: [measured], timeout: 8), .completed)
        XCTAssertTrue(overlay.label.contains("×"), "The overlay should report the compositor size")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Playback stats"
        shot.lifetime = .keepAlways
        add(shot)

        XCUIDevice.shared.orientation = .landscapeLeft
        let landscape = NSPredicate { object, _ in
            guard let window = object as? XCUIElement else { return false }
            return window.frame.width > window.frame.height
        }
        let rotated = XCTNSPredicateExpectation(predicate: landscape, object: app.windows.firstMatch)
        XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 5), .completed)
        // Selecting another tab in a saved workspace would change the user's layout.
        let program = app.buttons["Program"].firstMatch
        try XCTSkipIf(program.exists && !program.isSelected && !overlay.exists,
                      "Program is behind another tab in the saved iPad workspace.")
        let stillMeasured = XCTNSPredicateExpectation(predicate: reading, object: overlay)
        XCTAssertEqual(XCTWaiter.wait(for: [stillMeasured], timeout: 5), .completed)
        let wide = XCTAttachment(screenshot: app.screenshot())
        wide.name = "Playback stats in landscape"
        wide.lifetime = .keepAlways
        add(wide)
        // Rotation moves the phone's quality menu from Program to the fixed project bar.
        // Both the compact bar and the full Program header must expose it directly.
        guard preview.waitForHittable() else { return XCTFail("No reachable landscape preview quality menu") }
        assertMinimumTouchTarget(preview)
        XCTAssertEqual(preview.value as? String, original)
        preview.tap()
        XCTAssertTrue(stats.waitForHittable())
        stats.tap()
        XCTAssertTrue(overlay.waitForNonExistence(timeout: 4))
    }
}
