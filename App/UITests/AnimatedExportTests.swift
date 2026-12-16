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
        let export = app.buttons["animation.export"]
        @MainActor
        func selectFormat(_ name: String) {
            let format = app.buttons["Animation format"]
            XCTAssertTrue(format.waitForHittable())
            format.tap()
            let choice = app.buttons[name]
            XCTAssertTrue(choice.waitForHittable())
            choice.tap()
            // The menu can dismiss before SwiftUI publishes the new action and estimate.
            let selected = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "exists == true AND label == %@", "Export " + name), object: export)
            XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed)
        }
        selectFormat("Animated PNG")
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != %@", initial), object: estimate)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)
        capture("Animated PNG settings", app)
        selectFormat("GIF")
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", initial), object: estimate)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 5), .completed)
        app.sliders["Animation width"].adjust(toNormalizedSliderPosition: 0.1)
        app.sliders["Animation frame rate"].adjust(toNormalizedSliderPosition: 0)
        XCTAssertTrue(export.waitForHittable())
        XCTAssertEqual(export.label, "Export GIF")
        export.tap()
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
