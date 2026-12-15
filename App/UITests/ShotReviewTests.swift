import UIKit
import XCTest

final class ShotReviewTests: XCTestCase {
    @MainActor
    func testReviewContinuousSourceWithoutChangingTheTimeline() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let old = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = old }
        app.launchArguments = ["-demo"]
        app.launch()
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 30))
        if !red.isSelected { red.tap() }
        app.buttons["Effect Controls"].tap()
        app.buttons["Motion settings"].tap()
        let analysis = app.buttons["motion.analysis"]
        XCTAssertTrue(analysis.waitForExistence(timeout: 5))
        analysis.tap()
        let review = app.buttons["Review source shots"]
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        review.tap()
        let find = app.buttons["Find shots"]
        XCTAssertTrue(find.waitForExistence(timeout: 5))
        find.tap()
        let first = app.buttons["Preview shot 1"]
        XCTAssertTrue(first.waitForExistence(timeout: 30))
        first.tap()
        XCTAssertTrue(app.buttons["Mark source in and out"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Make subclips"].isEnabled)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Review source shot"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(first.waitForNonExistence(timeout: 5))
    }
}
