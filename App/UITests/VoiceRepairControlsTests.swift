import UIKit
import XCTest

final class VoiceRepairControlsTests: XCTestCase {
    @MainActor
    func testRepairLoudnessAndMarkedNoiseAvailability() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        let timeline = app.scrollViews["editor.timeline"]
        let tone = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Tone,'")).firstMatch
        if !tone.isHittable { timeline.swipeUp() }
        XCTAssertTrue(tone.waitForExistence(timeout: 5))
        tone.tap()
        app.buttons["Effect Controls"].tap()
        let audio = app.buttons["Audio settings"]
        if audio.waitForExistence(timeout: 1) { audio.tap() }
        let inspector = app.scrollViews.containing(.button, identifier: "audio.repair").firstMatch
        func reveal(_ id: String) -> XCUIElement {
            let button = app.buttons[id]
            XCTAssertTrue(button.waitForExistence(timeout: 4))
            for _ in 0..<5 where !button.isHittable { inspector.swipeUp(velocity: .slow) }
            return button
        }
        reveal("audio.repair").tap()
        reveal("audio.noise").tap()
        let marked = app.buttons["Learn between marks"]
        XCTAssertTrue(marked.waitForExistence(timeout: 3))
        XCTAssertFalse(marked.isEnabled)
        app.buttons["Learn automatically"].tap()
        XCTAssertTrue(app.sliders["audio.denoise.amount"].waitForExistence(timeout: 20))
        app.buttons["Undo"].tap()
        XCTAssertFalse(app.sliders["audio.denoise.amount"].exists)
        reveal("audio.measure").tap()
        XCTAssertTrue(app.descendants(matching: .any)["audio.truePeak"].waitForExistence(timeout: 30))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Clip loudness and audio repair"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
