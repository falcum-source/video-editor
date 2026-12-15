import UIKit
import XCTest

final class AutoCaptionTests: XCTestCase {
    @MainActor
    func testDemoCaptionStylesBeforeAskingForSpeechAccess() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        let tablet = UIDevice.current.userInterfaceIdiom == .pad
        device.orientation = tablet ? .landscapeLeft : .portrait
        defer { device.orientation = original }

        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let captions = app.buttons["Auto captions"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: captions)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        captions.tap()
        let generate = app.buttons["Generate captions"]
        XCTAssertTrue(generate.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Clean"].isSelected)
        XCTAssertGreaterThanOrEqual(generate.frame.height, 44)
        if tablet && app.frame.width >= 900 {
            // The action should occupy a small panel and leave the workspace visible.
            XCTAssertLessThan(generate.frame.width, app.frame.width * 0.55)
        }
        let boxed = app.buttons["Boxed"]
        XCTAssertTrue(boxed.waitForExistence(timeout: 5))
        boxed.tap()
        XCTAssertTrue(boxed.isSelected)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Auto captions style choices"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Customize style"].tap()
        let apply = app.buttons["Apply"]
        XCTAssertTrue(apply.waitForExistence(timeout: 5))
        apply.tap()
        let custom = app.buttons["Edit custom style"]
        XCTAssertTrue(custom.waitForExistence(timeout: 5))
        XCTAssertTrue(custom.isSelected)
        XCTAssertFalse(boxed.isSelected)
        app.buttons["Close"].tap()
        XCTAssertTrue(captions.waitForExistence(timeout: 5))
    }
}
