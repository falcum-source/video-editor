import XCTest

final class TitleStyleTests: XCTestCase {
    @MainActor
    func testDemoTitleStyleDraft() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let captions = app.buttons["Auto captions"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: captions)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        captions.tap()
        let customize = app.buttons["Customize style"]
        XCTAssertTrue(customize.waitForExistence(timeout: 5))
        customize.tap()
        let apply = app.buttons["Apply"]
        XCTAssertTrue(apply.waitForExistence(timeout: 5))
        XCTAssertTrue(app.sliders["Size"].waitForExistence(timeout: 5))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Title and caption style editor"
        shot.lifetime = .keepAlways
        add(shot)
        apply.tap()
        XCTAssertTrue(customize.waitForExistence(timeout: 5))
        app.buttons["Close"].tap()
    }
}
