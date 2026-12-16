import XCTest

final class EffectStackTests: XCTestCase {
    @MainActor
    func testBrowseAndEditEffects() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            XCTFail("No playable demo project")
            return
        }
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.appears(within: 5))
        if !red.isSelected { red.tap() }
        app.buttons["Effects"].tap()
        let addBlur = app.buttons["effect.add.gaussianBlur"]
        XCTAssertTrue(addBlur.appears(within: 3))
        XCTAssertEqual(addBlur.label, "Add Gaussian blur")
        XCTAssertGreaterThanOrEqual(addBlur.frame.width, 44)
        XCTAssertGreaterThanOrEqual(addBlur.frame.height, 44)
        capture("Effects browser", in: app)
        let category = app.buttons["effect.category"]
        XCTAssertTrue(category.waitForHittable())
        category.tap()
        app.descendants(matching: .any)["Keying"].firstMatch.tap()
        XCTAssertTrue(app.buttons["effect.add.removeBackground"].waitForHittable())
        XCTAssertFalse(addBlur.exists)
        category.tap()
        app.descendants(matching: .any)["Blur"].firstMatch.tap()
        XCTAssertTrue(addBlur.waitForHittable())
        addBlur.tap()
        let radius = app.sliders["effect.parameter.gaussianBlur.radius"]
        XCTAssertTrue(radius.appears(within: 3))
        let initialValue = radius.value as? String
        radius.adjust(toNormalizedSliderPosition: 0.6)
        XCTAssertNotEqual(radius.value as? String, initialValue)
        capture("Applied effect and parameter", in: app)
        app.buttons["Undo"].tap()
        XCTAssertEqual(radius.value as? String, initialValue)
        app.buttons["effect.remove.gaussianBlur"].tap()
        XCTAssertFalse(radius.exists)
        app.buttons["Undo"].tap()
        XCTAssertTrue(radius.appears(within: 3))
    }

    @MainActor
    func testPreviewWithoutSelectionDoesNotAddOrChangePanels() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForHittable())
        if red.isSelected { red.tap() }
        let effects = app.buttons["Effects"]
        XCTAssertTrue(effects.waitForHittable())
        effects.tap()
        let tile = app.buttons["effect.preview.motionBlur"]
        XCTAssertTrue(tile.waitForHittable())
        XCTAssertEqual(tile.label, "Preview Motion blur")
        let original = tile.frame
        let undo = app.buttons["Undo"]
        let hadUndo = undo.exists && undo.isEnabled
        tile.tap()
        let done = app.buttons["effect.preview.done"]
        XCTAssertTrue(done.waitForHittable())
        capture("Preview effect without a clip", in: app)
        done.tap()
        XCTAssertTrue(tile.waitForHittable())
        XCTAssertEqual(tile.frame.midX, original.midX, accuracy: 1)
        XCTAssertEqual(tile.frame.midY, original.midY, accuracy: 1)
        XCTAssertFalse(app.buttons["effect.remove.motionBlur"].exists)
        XCTAssertEqual(undo.exists && undo.isEnabled, hadUndo)
    }

    @MainActor
    func testSearchAndPreviewCanCancelOrApplyToTheSelectedClip() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        restoreEditorLayout(app)
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForHittable())
        if !red.isSelected { red.tap() }
        app.buttons["Effects"].tap()
        let mode = app.buttons["effect.previewMode"]
        XCTAssertTrue(mode.waitForHittable())
        assertMinimumTouchTarget(mode)
        mode.tap()
        let search = app.buttons["effect.search"]
        assertMinimumTouchTarget(search)
        search.tap()
        let query = app.textFields["effect.query"]
        XCTAssertTrue(query.waitForHittable())
        query.tap()
        query.typeText("stylize glow\n")
        let tile = app.buttons["effect.preview.outlineGlow"]
        XCTAssertTrue(tile.waitForHittable())
        XCTAssertFalse(app.buttons["effect.preview.motionBlur"].exists)
        tile.tap()
        let cancel = app.buttons["effect.preview.done"]
        XCTAssertTrue(cancel.waitForHittable())
        cancel.tap()
        XCTAssertTrue(tile.waitForHittable())
        XCTAssertTrue(app.buttons["Effects"].isSelected)
        XCTAssertTrue(red.isSelected)
        XCTAssertFalse(app.buttons["effect.remove.outlineGlow"].exists)
        tile.tap()
        let apply = app.buttons["effect.preview.apply"]
        XCTAssertTrue(apply.waitForHittable())
        apply.tap()
        let remove = app.buttons["effect.remove.outlineGlow"]
        XCTAssertTrue(remove.waitForHittable())
        XCTAssertTrue(app.buttons["Effect Controls"].isSelected)
        app.buttons["Undo"].tap()
        XCTAssertFalse(remove.exists)
    }

    @MainActor
    private func capture(_ name: String, in app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
