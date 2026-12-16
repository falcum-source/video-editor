import UIKit
import XCTest

final class ClipAnalysisTests: XCTestCase {
    @MainActor
    func testMusicLength() {
        openAnalysis("clips.remix")
        let app = XCUIApplication()
        let end = app.buttons["remix.end"]
        XCTAssertTrue(end.waitForHittable())
        assertMinimumTouchTarget(end)
        assertMinimumTouchTarget(app.buttons["remix.fade"])
        capture("Remix to length")

        end.tap()
        let duration = app.buttons["Duration"]
        XCTAssertTrue(duration.waitForHittable())
        duration.tap()
        let seconds = app.textFields["remix.seconds"]
        XCTAssertTrue(seconds.waitForHittable())
        seconds.tap()
        seconds.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 2) + "0")
        app.buttons["Done editing duration"].tap()
        let guidance = app.staticTexts["remix.guidance"]
        XCTAssertTrue(guidance.appears(within: 3))
        XCTAssertFalse(app.buttons["remix.apply"].exists)
        capture("Invalid remix duration")

        let advanced = app.buttons["remix.bars"]
        XCTAssertTrue(advanced.waitForHittable())
        advanced.tap()
        let fewer = app.buttons["Decrease intro bars"]
        if !fewer.isHittable { app.scrollViews["remix.panel"].swipeUp(velocity: .slow) }
        XCTAssertTrue(fewer.waitForHittable())
        assertMinimumTouchTarget(fewer)
        fewer.tap()
        XCTAssertEqual(fewer.value as? String, "1 bar")
        fewer.tap()
        XCTAssertFalse(fewer.isEnabled)
        capture("Short song settings")
    }

    @MainActor
    func testHighlightControls() {
        openAnalysis("clips.highlights")
        let app = XCUIApplication()
        let threshold = app.sliders["Threshold"]
        XCTAssertTrue(threshold.waitForExistence(timeout: 5))
        threshold.adjust(toNormalizedSliderPosition: 0.4)
        XCTAssertNotEqual(threshold.value as? String, "Auto")
        capture("Highlight threshold and padding")
    }

    @MainActor
    private func openAnalysis(_ identifier: String) {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["timeline.edit"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        let tone = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Tone,'")).firstMatch
        if !tone.isHittable { app.scrollViews["editor.timeline"].swipeUp() }
        tone.tap()
        app.buttons["timeline.edit"].tap()
        let tool = app.buttons[identifier]
        XCTAssertTrue(tool.waitForExistence(timeout: 5))
        if !tool.isHittable { app.scrollViews.containing(.button, identifier: identifier).firstMatch.swipeUp() }
        tool.tap()
    }

    @MainActor
    private func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIApplication().screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
