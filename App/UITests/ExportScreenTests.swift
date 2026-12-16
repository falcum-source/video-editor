import XCTest

final class ExportScreenTests: XCTestCase {
    @MainActor
    private func openExport() throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        openExportSheet(in: app)
        return app
    }

    @MainActor
    func testQueueSnapshotAndSiteGuides() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = try openExport()
        let platform = app.buttons["Platform preset"]
        XCTAssertTrue(platform.waitForHittable())
        assertMinimumTouchTarget(platform, name: "Platform preset")
        platform.tap()
        let reels = app.buttons["Instagram Reels 1080×1920"]
        XCTAssertTrue(reels.waitForHittable(timeout: 10))
        reels.tap()
        let zones = app.buttons["Safe zones"].firstMatch
        if !zones.exists || !zones.isHittable { app.swipeUp() }
        XCTAssertTrue(zones.waitForHittable())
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
        XCTAssertTrue(square.waitForHittable())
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

extension XCTestCase {
    @MainActor
    func openExportSheet(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let export = app.buttons["Export video"]
        guard export.waitForHittable(timeout: 30) else {
            return XCTFail("Export is not reachable on the editor toolbar", file: file, line: line)
        }
        assertMinimumTouchTarget(export, name: "Export", file: file, line: line)
        export.tap()
        XCTAssertTrue(app.buttons["Start export"].waitForHittable(), file: file, line: line)
    }

    @MainActor
    func openExportDestination(_ title: String, in app: XCUIApplication,
                               file: StaticString = #filePath, line: UInt = #line) {
        let link = app.buttons[title]
        // The links below the settings can be outside the form's visible rows on iPhone.
        for _ in 0..<3 {
            if link.exists && link.isHittable { break }
            app.swipeUp()
        }
        guard link.waitForHittable() else {
            return XCTFail("Cannot reach \(title) in Export", file: file, line: line)
        }
        link.tap()
    }
}
