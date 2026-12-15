import XCTest

final class CaptionTimingPanelTests: XCTestCase {
    @MainActor
    func testMixedTitleTrackIsProtected() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        app.buttons["Add title"].tap()
        let words = app.textViews["title.text"]
        XCTAssertTrue(words.waitForExistence(timeout: 5))
        words.tap()
        words.typeText("Last train home")
        app.buttons["Done"].firstMatch.tap()
        app.buttons["Auto captions"].tap()
        let track = app.buttons["captions.track"]
        XCTAssertTrue(track.waitForExistence(timeout: 5))
        track.tap()
        let titleTrack = app.buttons.matching(NSPredicate(format: "label CONTAINS ' · '")).firstMatch
        XCTAssertTrue(titleTrack.waitForExistence(timeout: 5))
        titleTrack.tap()
        app.buttons["Regroup captions"].tap()
        XCTAssertTrue(app.staticTexts["captions.timingWarning"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Review changes"].isEnabled)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Protect mixed tracks when regrouping captions"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Back to caption styles"].tap()
        XCTAssertTrue(app.buttons["Apply to track"].exists)
    }
}
