import UIKit
import XCTest

final class ClipAppearanceUITests: XCTestCase {
    @MainActor
    func testRenameFromClipMenuKeepsCapitalEInTextField() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let menu = app.buttons["timeline.edit"]
        XCTAssertTrue(menu.waitForHittable(timeout: 30))
        let red = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'editor.clip.' AND label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForHittable())
        let id = red.identifier
        if !red.isSelected { red.tap() }
        menu.tap()
        let rename = app.buttons["Rename clip"]
        XCTAssertTrue(rename.waitForHittable())
        rename.tap()
        let prompt = app.alerts["Rename clip"]
        let field = prompt.textFields.firstMatch
        XCTAssertTrue(field.waitForHittable())
        field.tap()
        field.typeText("Edit")
        prompt.buttons["Save"].tap()
        let close = app.buttons["Close clip actions"]
        XCTAssertTrue(close.waitForHittable())
        close.tap()
        let clip = app.buttons[id]
        XCTAssertTrue(clip.waitForHittable())
        XCTAssertTrue(clip.label.hasPrefix("Edit,"))
        XCTAssertFalse((clip.value as? String)?.contains("Disabled") == true)
    }

    @MainActor
    func testClipSettingsChangeTheTimelineAndLeaveTheClipSelectable() {
        continueAfterFailure = false
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        let red = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'editor.clip.' AND label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForHittable())
        let id = red.identifier
        if !red.isSelected { red.tap() }
        app.buttons["Effect Controls"].tap()
        app.revealClipActions()
        let rename = app.buttons["Rename clip"]
        if !rename.isHittable { app.scrollViews["editor.clipInspector"].swipeUp(velocity: .slow) }
        XCTAssertTrue(rename.waitForHittable())
        rename.tap()
        let prompt = app.alerts["Rename clip"]
        let field = prompt.textFields.firstMatch
        XCTAssertTrue(field.waitForHittable())
        field.tap()
        field.typeText("Intro")
        prompt.buttons["Save"].tap()
        let label = app.buttons["Clip label"]
        XCTAssertTrue(label.waitForHittable())
        label.tap()
        let teal = app.buttons["clip.label.teal"]
        XCTAssertTrue(teal.waitForHittable())
        assertMinimumTouchTarget(teal)
        XCTAssertTrue(app.buttons["clip.label.none"].isSelected)
        teal.tap()
        XCTAssertTrue(teal.waitForNonExistence(timeout: 5))
        XCTAssertEqual(label.value as? String, "Teal")
        app.buttons["Disable clip"].tap()
        XCTAssertTrue(app.buttons["Enable clip"].waitForExistence(timeout: 5))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Clip name, label and enable controls"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Timeline"].tap()
        let clip = app.buttons[id]
        XCTAssertTrue(clip.waitForHittable())
        XCTAssertTrue(clip.label.hasPrefix("Intro,"))
        XCTAssertTrue((clip.value as? String)?.contains("Teal label") == true)
        XCTAssertTrue((clip.value as? String)?.contains("Disabled") == true)
        if clip.isSelected { clip.tap() }
        clip.tap()
        XCTAssertTrue(clip.isSelected)
        app.buttons["Undo"].tap()
        XCTAssertFalse((clip.value as? String)?.contains("Disabled") == true)
        XCTAssertTrue((clip.value as? String)?.contains("Teal label") == true)
    }
}
