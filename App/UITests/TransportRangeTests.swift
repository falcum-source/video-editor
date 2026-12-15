import UIKit
import XCTest

final class TransportRangeTests: XCTestCase {
    @MainActor
    func testFrameInclusiveOutAndNavigation() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let before = device.orientation
        device.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        defer { device.orientation = before }
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let panel = app.buttons["Marks and shuttle"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: panel)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        app.buttons["Go to start"].tap()
        panel.tap()
        let markIn = app.buttons["Mark In"]
        XCTAssertTrue(markIn.waitForExistence(timeout: 5))
        markIn.tap()
        app.buttons["Step Forward One Frame"].tap()
        app.buttons["Mark Out"].tap()
        let first = app.buttons["Go to In"]
        let end = app.buttons["Go to Out"]
        XCTAssertEqual(first.value as? String, "00:00:00:00")
        XCTAssertEqual(end.value as? String, "00:00:00:02")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Frame stepping and timeline marks"
        shot.lifetime = .keepAlways
        add(shot)

        first.tap()
        let clock = app.staticTexts["shuttle.time"]
        let zero = NSPredicate(format: "label == '00:00:00:00'")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: zero, object: clock)], timeout: 4), .completed)
        app.buttons["Next Edit Point"].tap()
        XCTAssertNotEqual(clock.label, "00:00:00:00")
        app.buttons["Previous Edit Point"].tap()
        XCTAssertTrue(app.buttons["Shuttle Backward"].exists)
        app.buttons["Shuttle Forward"].tap()
        app.buttons["Stop"].tap()
        app.buttons["Clear In and Out"].tap()
        XCTAssertFalse(first.isEnabled)
        XCTAssertFalse(end.isEnabled)
        app.buttons["Close"].tap()
        app.buttons["Undo"].tap()
        XCTAssertEqual(panel.value as? String, "Marked")
    }
}
