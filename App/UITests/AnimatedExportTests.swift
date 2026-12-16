import XCTest

final class AnimatedExportTests: XCTestCase {
    @MainActor
    func testAnimationEstimateAndGIF() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["-demo"]
        app.launch()
        openExportSheet(in: app)
        openExportDestination("Animated image", in: app)
        let estimate = app.descendants(matching: .any)["Animation estimate"]
        XCTAssertTrue(estimate.waitForExistence(timeout: 5))
        let initial = try XCTUnwrap(estimate.value as? String)
        app.buttons["Animation format"].tap()
        app.buttons["Animated PNG"].tap()
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != %@", initial), object: estimate)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)
        capture("Animated PNG settings", app)
        app.buttons["Animation format"].tap()
        app.buttons["GIF"].tap()
        app.sliders["Animation width"].adjust(toNormalizedSliderPosition: 0.1)
        app.sliders["Animation frame rate"].adjust(toNormalizedSliderPosition: 0)
        app.buttons["Export GIF"].tap()
        XCTAssertTrue(app.buttons["Save to Photos"].waitForExistence(timeout: 90))
        capture("Animated GIF ready to share", app)
    }

    @MainActor
    private func capture(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
