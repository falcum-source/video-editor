import UIKit
import XCTest

final class ClipAnalysisTests: XCTestCase {
    @MainActor
    func testMusicLength() {
        openAnalysis("clips.remix")
        XCTAssertTrue(XCUIApplication().buttons["remix.end"].waitForExistence(timeout: 5))
        capture("Remix to length")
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
