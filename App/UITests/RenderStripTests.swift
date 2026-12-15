import XCTest

final class RenderStripTests: XCTestCase {
    @MainActor
    func testMotionBlurMarksHeavyPreviewUntilUndo() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let previous = device.orientation
        device.orientation = .portrait
        defer { device.orientation = previous }

        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-renderCacheAuto", "off"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        let bar = app.descendants(matching: .any)["timeline.renderStatus"]
        assertStatus(bar, "Live")
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        if !red.isSelected { red.tap() }
        app.buttons["Effects"].tap()
        let effect = app.buttons["effect.add.motionBlur"]
        XCTAssertTrue(effect.waitForExistence(timeout: 5))
        effect.tap()
        app.buttons["Timeline"].tap()
        assertStatus(bar, "Needs rendering")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Heavy preview under the timeline ruler"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Undo"].tap()
        assertStatus(bar, "Live")
    }

    @MainActor
    private func assertStatus(_ bar: XCUIElement, _ status: String) {
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND value == %@", status),
                                                object: bar)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)
    }
}
