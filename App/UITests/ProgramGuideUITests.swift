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
        choose("Title safe (90%)", expecting: quality + ", Title safe (90%), Rule of thirds")
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        let image = XCTAttachment(screenshot: app.editorScreenshot())
        image.name = "Program with title safe and thirds"
        image.lifetime = .keepAlways
        add(image)
        choose("Hide all guides", expecting: quality)
    }

    @MainActor
    func testInspectPixelsAndReturnToFitWithoutChangingQuality() throws {
        continueAfterFailure = false
        let previous = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = previous }
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let zoom = app.buttons["Program zoom"].firstMatch
        XCTAssertTrue(zoom.waitForHittable(timeout: 30))
        assertMinimumTouchTarget(zoom)
        let quality = app.buttons["Preview quality"].firstMatch
        let before = try XCTUnwrap(quality.value as? String)
        let buttons = app.buttons
        let play = buttons["editor.play"]
        XCTAssertTrue(play.waitForHittable(timeout: 30))
        let location = play.frame
        zoom.tap()
        let double = buttons["program.zoom.200%"].firstMatch
        XCTAssertTrue(double.waitForHittable())
        double.tap()
        let hand = buttons["Inspect picture"].firstMatch
        XCTAssertTrue(hand.waitForHittable())
        XCTAssertEqual(zoom.value as? String, "200%")
        hand.swipeLeft()
        let image = XCTAttachment(screenshot: app.editorScreenshot())
        image.name = "Inspect Program at 200 percent"
        image.lifetime = .keepAlways
        add(image)
        hand.doubleTap()
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Fit"), object: zoom)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 8), .completed)
        XCTAssertEqual(quality.value as? String, before)
        XCTAssertEqual(play.frame, location)
        XCTAssertTrue(app.buttons["Back to projects"].firstMatch.isHittable)
    }

    @MainActor
    func testComparisonKeepsPlaybackAndTheTimelineIndependent() throws {
        continueAfterFailure = false
        let previous = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = previous }
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let play = app.buttons["editor.play"]
        XCTAssertTrue(play.waitForHittable(timeout: 30))
        let red = app.buttons["Red, V1"]
        XCTAssertTrue(red.waitForHittable())
        red.tap()
        let compare = app.buttons["Compare clip"].firstMatch
        XCTAssertTrue(compare.waitForHittable())
        assertMinimumTouchTarget(compare)
        let location = play.frame
        let time = app.staticTexts["editor.timecode"].value as? String
        for mode in ["Split", "Side by side"] {
            compare.tap()
            let option = app.buttons["program.compare." + mode].firstMatch
            XCTAssertTrue(option.waitForHittable())
            option.tap()
            let before = app.descendants(matching: .any)["program.before"].firstMatch
            let delivered = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Ready"), object: before)
            XCTAssertEqual(XCTWaiter.wait(for: [delivered], timeout: 20), .completed)
            if mode == "Split" {
                let line = app.descendants(matching: .any)["Comparison divider"].firstMatch
                XCTAssertTrue(line.waitForHittable())
                assertMinimumTouchTarget(line)
                line.swipeRight()
            }
            XCTAssertEqual(play.frame, location)
            XCTAssertEqual(app.staticTexts["editor.timecode"].value as? String, time)
            let image = XCTAttachment(screenshot: app.editorScreenshot())
            image.name = "Compare Program " + mode
            image.lifetime = .keepAlways
            add(image)
        }
        play.tap()
        let off = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Off"), object: compare)
        XCTAssertEqual(XCTWaiter.wait(for: [off], timeout: 8), .completed)
    }
}
