import XCTest

final class ExportScreenTests: XCTestCase {
    @MainActor
    func testDemoExport() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let export = app.buttons["Export video"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: export)
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            XCTFail("No exportable demo project")
            return
        }
        export.tap()
        let start = app.buttons["Start export"]
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        let settings = XCTAttachment(screenshot: app.screenshot())
        settings.name = "Export options"
        settings.lifetime = .keepAlways
        add(settings)
        start.tap()
        let share = app.buttons["Share or save video"]
        XCTAssertTrue(share.waitForExistence(timeout: 90))
        let finished = XCTAttachment(screenshot: app.screenshot())
        finished.name = "Completed demo export"
        finished.lifetime = .keepAlways
        add(finished)
        app.buttons["Done"].tap()
        XCTAssertTrue(export.waitForExistence(timeout: 5))
    }
}
