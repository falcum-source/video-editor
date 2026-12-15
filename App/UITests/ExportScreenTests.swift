import XCTest

final class ExportScreenTests: XCTestCase {
    @MainActor
    private func openExport() throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let export = app.buttons["Export video"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: export)
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            throw NSError(domain: "No exportable demo project", code: 1)
        }
        export.tap()
        XCTAssertTrue(app.buttons["Start export"].waitForExistence(timeout: 5))
        return app
    }

    @MainActor
    func testQueueSnapshotAndSiteGuides() throws {
        let app = try openExport()
        app.buttons["Platform preset"].tap()
        let reels = app.buttons["Instagram Reels 1080×1920"]
        XCTAssertTrue(reels.waitForExistence(timeout: 5))
        reels.tap()
        let zones = app.buttons["Safe zones"].firstMatch
        if !zones.isHittable { app.swipeUp() }
        XCTAssertTrue(zones.waitForExistence(timeout: 5))
        zones.tap()
        capture("Site checks", in: app)
        app.buttons["Add to queue"].tap()
        XCTAssertTrue(app.navigationBars["Export queue"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Instagram Reels 1080×1920"].waitForExistence(timeout: 5))
        capture("Queued video", in: app)
    }

    @MainActor
    func testDemoExport() throws {
        let app = try openExport()
        capture("Export options", in: app)
        let estimate = app.descendants(matching: .any)["Export estimate"]
        XCTAssertTrue(estimate.exists)
        let initialSize = try XCTUnwrap(estimate.value as? String)
        app.buttons["Export preset"].tap()
        let square = app.buttons["Instagram square"]
        XCTAssertTrue(square.waitForExistence(timeout: 5))
        square.tap()
        let updated = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != %@", initialSize),
                                                object: estimate)
        XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 5), .completed)
        app.buttons["Advanced settings"].tap()
        capture("Advanced export settings", in: app)
        app.buttons["Start export"].tap()
        if app.buttons["Cancel export"].waitForExistence(timeout: 3) {
            capture("Export progress", in: app)
        }
        XCTAssertTrue(app.buttons["Share or save video"].waitForExistence(timeout: 90))
        XCTAssertTrue(app.buttons["Save to Photos"].exists)
        capture("Completed demo export", in: app)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["Export video"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testAudioExport() throws {
        let app = try openExport()
        app.segmentedControls.buttons["Audio only"].tap()
        XCTAssertFalse(app.buttons["Advanced settings"].exists)
        capture("Audio export settings", in: app)
        app.buttons["Start export"].tap()
        XCTAssertTrue(app.buttons["Share or save audio"].waitForExistence(timeout: 90))
        XCTAssertFalse(app.buttons["Save to Photos"].exists)
        capture("Completed audio export", in: app)
    }

    @MainActor
    private func capture(_ name: String, in app: XCUIApplication) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }
}
