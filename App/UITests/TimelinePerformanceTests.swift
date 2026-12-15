import XCTest

final class TimelinePerformanceTests: XCTestCase {
    // Set DESTINOVA_SCROLL_METRICS=1 in Xcode's Test environment. Compare runs on the same
    // device and orientation because the gesture length depends on the visible timeline width.
    @MainActor
    func testDemoScrub() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DESTINOVA_SCROLL_METRICS"] == "1",
                          "Opt in to measure timeline scrolling on a device.")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        let timeline = app.scrollViews["editor.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        let clock = app.staticTexts["editor.timecode"]
        let initial = "00:00:00:00"
        let from = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.80, dy: 0.10))
        let to = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.20, dy: 0.10))

        // Keep startup, seeking back and the timecode checks outside the measurement.
        let options = XCTMeasureOptions()
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        measure(metrics: [XCTOSSignpostMetric.scrollDraggingMetric, XCTMemoryMetric(application: app)],
                options: options) {
            app.buttons["Go to start"].tap()
            let reset = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", initial), object: clock)
            XCTAssertEqual(XCTWaiter.wait(for: [reset], timeout: 5), .completed)
            startMeasuring()
            from.press(forDuration: 0.1, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.3)
            stopMeasuring()
            let changed = NSPredicate(format: "value != nil AND value != %@", initial)
            let moved = XCTNSPredicateExpectation(predicate: changed, object: clock)
            XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 5), .completed)
        }
    }
}
