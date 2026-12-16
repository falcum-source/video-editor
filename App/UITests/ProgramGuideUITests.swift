import UIKit
import XCTest

final class ProgramGuideUITests: XCTestCase {
    @MainActor
    func testCombineAndClearProgramGuidesWithoutChangingPreviewQuality() throws {
        continueAfterFailure = false
        let previous = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = previous }
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let preview = app.buttons["Preview quality"].firstMatch
        XCTAssertTrue(preview.waitForHittable(timeout: 30))
        assertMinimumTouchTarget(preview)
        let quality = try XCTUnwrap(preview.value as? String)
        XCTAssertFalse(quality.contains(","))
        func choose(_ name: String, expecting value: String) {
            preview.tap()
            let menu = app.buttons["View guides"].firstMatch
            XCTAssertTrue(menu.waitForHittable())
            menu.tap()
            let option = app.buttons[name].firstMatch
            XCTAssertTrue(option.waitForHittable())
            option.tap()
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value),
                                                    object: preview)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)
        }
        choose("Rule of thirds", expecting: quality + ", Rule of thirds")
        choose("Title safe (80%)", expecting: quality + ", Title safe (80%), Rule of thirds")
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = "Program with title safe and thirds"
        image.lifetime = .keepAlways
        add(image)
        choose("Hide all guides", expecting: quality)
    }
}
