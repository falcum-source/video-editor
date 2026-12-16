import UIKit
import XCTest

final class CaptionTimingPanelTests: XCTestCase {
    @MainActor
    func testCaptionExitAtLargeTextInBothOrientations() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        defer { device.orientation = original }
        device.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXL"]
        app.launch()
        let captions = app.buttons["Auto captions"]
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            device.orientation = orientation
            XCTAssertTrue(captions.waitForHittable(timeout: 30))
            assertMinimumTouchTarget(captions)
            captions.tap()
            let close = app.buttons["Close"].firstMatch
            XCTAssertTrue(close.waitForHittable())
            assertMinimumTouchTarget(close)
            close.tap()
            XCTAssertTrue(app.buttons["Back to projects"].waitForHittable())
        }
    }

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
        XCTAssertTrue(words.appears(within: 5))
        words.tap()
        words.typeText("Last train home")
        app.buttons["Done"].firstMatch.tap()
        app.buttons["Auto captions"].tap()
        let track = app.buttons["captions.track"]
        XCTAssertTrue(track.appears(within: 5))
        track.tap()
        let titleTrack = app.buttons.matching(NSPredicate(format: "label CONTAINS ' · '")).firstMatch
        XCTAssertTrue(titleTrack.appears(within: 5))
        titleTrack.tap()
        app.buttons["Regroup captions"].tap()
        XCTAssertTrue(app.staticTexts["captions.timingWarning"].appears(within: 5))
        XCTAssertFalse(app.buttons["Review changes"].isEnabled)
        let shot = XCTAttachment(screenshot: app.editorScreenshot())
        shot.name = "Protect mixed tracks when regrouping captions"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Back to caption styles"].tap()
        XCTAssertTrue(app.buttons["Apply to track"].exists)

        // Translation can copy the titles but must never hide mixed video.
        let translate = app.buttons["Translate captions"]
        XCTAssertTrue(translate.waitForHittable())
        XCTAssertGreaterThanOrEqual(translate.frame.height, 44)
        translate.tap()
        XCTAssertTrue(app.staticTexts["captions.translation.track"].appears(within: 5))
        let choice = app.buttons["captions.translation.submit"]
        let status = app.staticTexts["captions.translation.status"]
        XCTAssertTrue(status.appears(within: 15))
        if status.label.contains("Choose both languages") {
            XCTAssertTrue(choice.exists)
            XCTAssertFalse(choice.isEnabled)
            XCTAssertTrue(app.buttons["From"].exists)
            XCTAssertTrue(app.buttons["To"].exists)
            XCTAssertFalse(app.switches["Hide original track"].exists)
        }
        let close = app.buttons["Close auto captions"]
        XCTAssertTrue(close.waitForHittable())
        assertMinimumTouchTarget(close)
        app.buttons["Back to auto captions"].tap()
        XCTAssertTrue(app.buttons["Apply to track"].appears(within: 5))
    }
}
