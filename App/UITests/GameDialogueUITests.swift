import UIKit
import XCTest

/// No photo library, camera, microphone or speech recognition access.
final class GameDialogueUITests: XCTestCase {
    @MainActor
    private func capture(_ name: String, in app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    private func openDemo() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-demoGameDialogue"]
        app.launch()
        let button = app.buttons["Auto captions"]
        XCTAssertTrue(button.waitForHittable(timeout: 30))
        // Both words must already have appeared and the second pop settled.
        let clock = app.staticTexts["editor.timecode"].firstMatch
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '00:00:00:44'"), object: clock)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
        return app
    }

    /// Compact height can hide the last rows. Start the drag inside the
    /// vertical form rather than in the horizontal preset strip.
    @MainActor
    private func reveal(_ row: XCUIElement, in app: XCUIApplication, action: String = "Generate captions") {
        XCTAssertTrue(row.appears(within: 5))
        // A partially exposed row can be hittable even though the pinned
        // Generate button covers its label or the switch on the right.
        let submit = app.buttons[action]
        XCTAssertTrue(submit.appears(within: 5))
        XCTAssertTrue(app.buttons["caption.speakers"].appears(within: 5))
        let form = app.scrollViews.containing(.button, identifier: "caption.speakers").firstMatch
        for _ in 0..<3 {
            let missing = row.frame.maxY - submit.frame.minY
            if missing <= 1 && row.isHittable { break }
            XCTAssertTrue(form.appears(within: 5))
            let height = min(form.frame.maxY, submit.frame.minY) - form.frame.minY
            XCTAssertGreaterThan(height, 0)
            let start = form.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: 7, dy: height * 0.8))
            let distance = min(height * 0.5, max(48, missing + 12))
            let end = start.withOffset(CGVector(dx: 0, dy: -distance))
            start.press(forDuration: 0.08, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        XCTAssertTrue(row.waitForHittable())
    }

    @MainActor
    func testGameDialoguePreviewAndPreset() {
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        defer { device.orientation = original }
        let app = openDemo()
        capture("Game dialogue - bottom centre without a face", in: app)
        app.buttons["Auto captions"].tap()
        let preset = app.buttons["Game dialogue"]
        XCTAssertTrue(preset.waitForHittable())
        assertMinimumTouchTarget(preset)
        preset.tap()
        XCTAssertTrue(preset.isSelected)
        let toggle = app.switches["captions.followSpeaker"]
        reveal(toggle, in: app, action: "Detect & generate captions")
        XCTAssertEqual(toggle.value as? String, "1")
        capture("Game dialogue - preset and tracking", in: app)
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "0")
    }

    @MainActor
    func testGameDialogueSpeakerInspectorAndColourPicker() {
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        defer { device.orientation = original }
        let app = openDemo()
        app.buttons["Auto captions"].tap()
        let speakers = app.buttons["caption.speakers"]
        reveal(speakers, in: app)
        XCTAssertTrue(app.buttons["caption.speaker"].exists)
        assertMinimumTouchTarget(speakers)
        speakers.tap()
        let first = app.buttons["caption.speakers.edit.0"]
        let second = app.buttons["caption.speakers.edit.1"]
        reveal(second, in: app)
        XCTAssertTrue(first.waitForHittable())
        XCTAssertTrue(first.label.contains("Nova"))
        XCTAssertTrue(second.label.contains("Rowan"))
        capture("Game dialogue - speakers on this track", in: app)
        first.tap()
        let red = app.buttons["caption.speakers.color.0"]
        XCTAssertTrue(red.waitForHittable())
        XCTAssertTrue(red.isSelected)
        XCTAssertTrue(app.textFields["caption.speakers.name"].exists)
        let save = app.buttons["caption.speakers.save"]
        XCTAssertTrue(save.exists)
        XCTAssertFalse(save.isEnabled)
        capture("Game dialogue - speaker name and colour", in: app)
        let yellow = app.buttons["caption.speakers.color.2"]
        XCTAssertTrue(yellow.waitForHittable())
        yellow.tap()
        XCTAssertTrue(yellow.isSelected)
        XCTAssertFalse(red.isSelected)
        XCTAssertTrue(save.waitForHittable())
    }
}
