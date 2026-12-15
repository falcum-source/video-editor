import XCTest

final class AutoCaptionTests: XCTestCase {
    @MainActor
    func testDemoCaptionStylesBeforeAskingForSpeechAccess() {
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
        let boxed = app.buttons["Boxed"]
        XCTAssertTrue(boxed.waitForExistence(timeout: 5))
        boxed.tap()
        XCTAssertTrue(boxed.isSelected)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Auto captions style choices"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Close"].tap()
        XCTAssertTrue(captions.waitForExistence(timeout: 5))
    }
}
