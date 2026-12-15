import UIKit
import XCTest

final class StudioWorkspaceTests: XCTestCase {
    @MainActor
    func testLandscapeEffectPanels() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            return XCTFail("No playable demo project")
        }
        app.buttons["Layout"].tap()
        app.buttons["Restore layout"].tap()
        let clip = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(clip.waitForExistence(timeout: 5))
        if !clip.isSelected { clip.tap() }
        app.buttons["Effects"].tap()
        let tile = app.buttons["effect.add.motionBlur"]
        XCTAssertTrue(tile.waitForExistence(timeout: 4))
        XCTAssertGreaterThanOrEqual(tile.frame.height, 44)
        tile.tap()
        let slider = app.sliders["effect.parameter.motionBlur.shutterAngle"]
        XCTAssertTrue(slider.waitForExistence(timeout: 4))
        let play = app.buttons["editor.play"]
        XCTAssertLessThan(tile.frame.maxX, play.frame.minX)
        XCTAssertLessThan(play.frame.maxX, slider.frame.minX)
        app.buttons["Add Shutter angle keyframe"].tap()
        XCTAssertTrue(app.buttons["Remove Shutter angle keyframe"].waitForExistence(timeout: 4))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Effects, Program and Effect Controls"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Motion blur"].tap()
        XCTAssertFalse(slider.exists)
        app.buttons["Gaming"].tap()
        app.buttons["Mirror"].tap()
        let mode = app.buttons["Mode"].firstMatch
        XCTAssertTrue(mode.waitForExistence(timeout: 4))
        mode.tap()
        app.descendants(matching: .any)["Four ways"].firstMatch.tap()
        let gaming = XCTAttachment(screenshot: app.screenshot())
        gaming.name = "Mirror mode choices in the compact inspector"
        gaming.lifetime = .keepAlways
        add(gaming)
        app.buttons["Presets"].tap()
        app.buttons["Cinematic bars"].tap()
        XCTAssertTrue(app.buttons["effect.remove.letterbox"].waitForExistence(timeout: 4))
        app.buttons["Undo"].tap()
        XCTAssertFalse(app.buttons["effect.remove.letterbox"].exists)
        app.buttons["Combine effects tabs"].tap()
        XCTAssertTrue(app.buttons["Effect Controls"].waitForExistence(timeout: 4))
        app.buttons["Layout"].tap()
        app.buttons["Restore layout"].tap()
    }
}
