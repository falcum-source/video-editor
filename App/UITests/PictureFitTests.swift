import UIKit
import XCTest

final class PictureFitTests: XCTestCase {
    @MainActor
    func testClipFitSurvivesResetAndDefaultChanges() {
        continueAfterFailure = false
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        restoreEditorLayout(app)
        let red = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'editor.clip.' AND label BEGINSWITH 'Red,'"
        )).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        if !red.isSelected { red.tap() }
        app.buttons["Effect Controls"].tap()
        app.buttons["Motion settings"].tap()
        let fit = app.buttons["Clip fit"]
        scrollInspectorTo(fit, in: app)
        fit.tap()
        let fill = app.buttons["Fill"].firstMatch
        XCTAssertTrue(fill.waitForHittable())
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Clip fit choices"
        shot.lifetime = .keepAlways
        add(shot)
        fill.tap()
        let filled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND value == 'Fill'"),
                                                object: fit)
        XCTAssertEqual(XCTWaiter.wait(for: [filled], timeout: 5), .completed)
        let reset = app.buttons["Reset motion"]
        scrollInspectorTo(reset, in: app)
        reset.tap()
        scrollInspectorTo(fit, in: app)
        XCTAssertEqual(fit.value as? String, "Fill")
        let layout = app.buttons["Layout"]
        XCTAssertTrue(layout.waitForHittable())
        layout.tap()
        let defaults = app.buttons["Fit for new clips"].firstMatch
        XCTAssertTrue(defaults.waitForHittable())
        defaults.tap()
        let stretch = app.buttons["Stretch"].firstMatch
        XCTAssertTrue(stretch.waitForHittable())
        stretch.tap()
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND value == 'Default fit'"),
                                                object: app.buttons["editor.undo"].firstMatch)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)
        XCTAssertEqual(fit.value as? String, "Fill")
    }
}
