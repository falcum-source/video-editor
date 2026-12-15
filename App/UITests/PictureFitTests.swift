import XCTest

final class PictureFitTests: XCTestCase {
    @MainActor
    func testClipFitSurvivesResetAndDefaultChanges() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            return XCTFail("No playable demo project")
        }
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        if !red.isSelected { red.tap() }
        app.buttons["Effect Controls"].tap()
        app.buttons["Motion settings"].tap()
        let fit = app.buttons["Clip fit"]
        XCTAssertTrue(fit.waitForExistence(timeout: 5))
        fit.tap()
        let fill = app.buttons["Fill"]
        XCTAssertTrue(fill.waitForExistence(timeout: 3))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Clip fit choices"
        shot.lifetime = .keepAlways
        add(shot)
        fill.tap()
        let reset = app.buttons.matching(NSPredicate(
            format: "label == 'Reset picture settings' OR label == 'Reset motion'"
        )).firstMatch
        XCTAssertTrue(reset.waitForExistence(timeout: 3))
        reset.tap()
        app.buttons["Layout"].tap()
        app.buttons["Fit for new clips"].tap()
        app.buttons["Stretch"].tap()
        XCTAssertEqual(fit.value as? String, "Fill")
    }
}
