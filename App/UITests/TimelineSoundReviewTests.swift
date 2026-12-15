import UIKit
import XCTest

final class TimelineSoundReviewUITests: XCTestCase {
    @MainActor
    func testReviewControlsDoNotEditTheTimeline() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let button = app.buttons["audio.review"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: button)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        if !button.isHittable { app.scrollViews.containing(.button, identifier: "audio.review").firstMatch.swipeLeft() }
        button.tap()
        let threshold = app.sliders["Threshold"]
        XCTAssertTrue(threshold.waitForExistence(timeout: 5))
        threshold.adjust(toNormalizedSliderPosition: 0.6)
        let before = XCTAttachment(screenshot: app.screenshot())
        before.name = "Review pauses before removing"
        before.lifetime = .keepAlways
        add(before)
        app.buttons["Sync by sound"].tap()
        XCTAssertTrue(app.buttons["audio.review.scan"].waitForExistence(timeout: 5))
        let after = XCTAttachment(screenshot: app.screenshot())
        after.name = "Choose moving and fixed recordings"
        after.lifetime = .keepAlways
        add(after)
        app.buttons["Close sound tools"].tap()
        XCTAssertFalse(app.buttons["Undo"].isEnabled)
    }
}
