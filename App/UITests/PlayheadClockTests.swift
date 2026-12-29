import XCTest

final class PlayheadClockTests: XCTestCase {
    @MainActor
    func testPlayPauseAndReturnToStart() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let play = app.buttons["editor.play"]
        let clock = app.staticTexts["editor.timecode"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: play)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        guard let start = clock.value as? String else { return XCTFail("Missing initial timecode") }
        let red = app.buttons["Red, V1"]
        let origin = red.frame.minX
        // The demo lasts nine seconds. Two simultaneous predicate waiters can
        // spend that time taking competing snapshots of the scrolling timeline.
        let moving = app.staticTexts.matching(NSPredicate(
            format: "identifier == 'editor.timecode' AND value != nil AND value != %@", start
        )).firstMatch
        let pause = app.buttons.matching(NSPredicate(
            format: "identifier == 'editor.play' AND label == 'Pause'"
        )).firstMatch
        play.tap()
        XCTAssertTrue(moving.appears(within: 6))
        // Only a live Pause button can satisfy the tap, never a replay at the end.
        pause.tap()
        let paused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Play'"), object: play)
        XCTAssertEqual(XCTWaiter.wait(for: [paused], timeout: 4), .completed)
        XCTAssertNotEqual(clock.value as? String, start)
        app.buttons["Go to start"].tap()
        let reset = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", start), object: clock)
        XCTAssertEqual(XCTWaiter.wait(for: [reset], timeout: 4), .completed)
        XCTAssertTrue(red.waitForExistence(timeout: 4))
        XCTAssertEqual(red.frame.minX, origin, accuracy: 2)
        XCTAssertFalse(app.buttons["Undo"].isEnabled)
    }
}
