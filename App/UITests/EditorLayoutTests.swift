import UIKit
import XCTest

final class EditorLayoutTests: XCTestCase {
    @MainActor
    func testLargeTypeTabsKeepTheirNamesAndTargetsInLandscape() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = .landscapeLeft
        defer { device.orientation = original }
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXL"]
        app.launch()
        let play = app.buttons["editor.play"]
        XCTAssertTrue(play.waitForHittable(timeout: 30))
        restoreEditorLayout(app)
        let desktop = UIDevice.current.userInterfaceIdiom == .pad && app.frame.width >= 720
        let names = [desktop ? "Project" : "Timeline", "Effects", "Effect Controls"]
        let tabs = names.map { app.buttons[$0] }
        for tab in tabs {
            XCTAssertTrue(tab.waitForHittable())
            assertMinimumTouchTarget(tab)
        }
        let before = tabs.map { $0.frame }
        let monitor = play.frame
        for (index, tab) in tabs.enumerated() {
            if index > 0 { XCTAssertLessThanOrEqual(before[index - 1].maxX, before[index].minX + 1) }
            tab.coordinate(withNormalizedOffset: CGVector(dx: 0.18, dy: 0.75)).tap()
            XCTAssertTrue(tab.isSelected, names[index])
            XCTAssertEqual(tabs.filter { $0.isSelected }.count, 1)
            XCTAssertEqual(tabs.map { $0.frame }, before)
            XCTAssertEqual(play.frame, monitor)
            XCTAssertTrue(app.buttons["Back to projects"].isHittable)
        }
        tabs[0].tap()
        if !desktop {
            let gallery = app.buttons["Show media browser"]
            let program = app.buttons["Show preview"]
            XCTAssertTrue(gallery.waitForHittable())
            gallery.tap()
            XCTAssertTrue(program.waitForHittable())
            assertMinimumTouchTarget(program)
            XCTAssertTrue(app.buttons["Back to projects"].isHittable)
            program.tap()
            XCTAssertTrue(gallery.waitForHittable())
            XCTAssertEqual(tabs.map { $0.frame }, before)
            XCTAssertEqual(play.frame, monitor)
        }
    }

    @MainActor
    func testPhoneHistoryStaysBesideTheScrollingClock() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = .portrait
        defer { device.orientation = original }
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
                               "-workspace.monitorPercent", "40"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        restoreEditorLayout(app)
        let track = app.buttons["V1 track controls"]
        XCTAssertTrue(track.waitForHittable())
        track.tap()
        let lock = app.trimCommand("Lock")
        XCTAssertTrue(lock.waitForHittable())
        lock.tap()
        undoInspectorEdit(app, expecting: "Lock")
        let undo = app.buttons["editor.undo"]
        let redo = app.buttons["editor.redo"]
        let strip = app.scrollViews["editor.transportScroll"]
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            device.orientation = orientation
            let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { object, _ in
                guard let window = object as? XCUIElement else { return false }
                return (window.frame.width > window.frame.height) == orientation.isLandscape
            }, object: app.windows.firstMatch)
            XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 10), .completed)
            XCTAssertTrue(strip.waitForExistence(timeout: 5))
            XCTAssertTrue(redo.waitForHittable())
            assertMinimumTouchTarget(undo)
            assertMinimumTouchTarget(redo)
            XCTAssertEqual(strip.frame.maxX, undo.frame.minX, accuracy: 1)
            XCTAssertEqual(undo.frame.maxX, redo.frame.minX, accuracy: 1)
            let edge = redo.frame
            XCTAssertTrue(app.buttons["Marks and shuttle"].waitForHittable())
            strip.swipeRight()
            XCTAssertEqual(redo.frame, edge)
            XCTAssertTrue(redo.isHittable)
            strip.swipeLeft()
            for name in ["Back to projects", "Layout", "Split at playhead", "Export video"] {
                XCTAssertTrue(app.buttons[name].isHittable, name)
            }
        }
        let shot = XCTAttachment(screenshot: app.editorScreenshot())
        shot.name = "History beside the large timecode"
        shot.lifetime = .keepAlways
        add(shot)
        redo.tap()
        XCTAssertTrue(undo.waitForHittable())
        XCTAssertEqual(undo.value as? String, "Lock")
    }

    @MainActor
    func testDemoEditorLayout() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        app.launch()

        let play = app.buttons["editor.play"]
        let ready = NSPredicate(format: "exists == true AND enabled == true")
        let loaded = XCTNSPredicateExpectation(predicate: ready, object: play)
        guard XCTWaiter.wait(for: [loaded], timeout: 30) == .completed else {
            XCTFail("The demo did not open a playable timeline.")
            return
        }

        // Layout preferences survive relaunches. Capture the same starting layout on both devices.
        restoreEditorLayout(app)

        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            let landscape = orientation == .landscapeLeft
            let rotated = NSPredicate { object, _ in
                guard let window = object as? XCUIElement else { return false }
                let size = window.frame.size
                return size.width > 0 && (size.width > size.height) == landscape
            }
            let settled = XCTNSPredicateExpectation(predicate: rotated, object: app.windows.firstMatch)
            XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 5), .completed)
            XCTAssertTrue(app.staticTexts["editor.timecode"].exists)
            for name in ["Go to start", "editor.play", "Undo", "Redo", "Add media", "Split at playhead",
                         "Delete selected clip", "Ripple delete", "Add track", "Export video"] {
                let button = app.buttons[name].firstMatch
                XCTAssertTrue(button.exists, name)
                guard button.exists else { continue }
                assertMinimumTouchTarget(button, name: name)
                if name == "Export video" { XCTAssertTrue(button.waitForHittable()) }
            }
            let strip = app.scrollViews["editor.tools"]
            let export = app.buttons["Export video"]
            let position = export.frame
            if !app.buttons["Voice-over"].isHittable {
                strip.swipeLeft()
                XCTAssertTrue(app.buttons["Voice-over"].waitForHittable())
                XCTAssertTrue(export.isHittable)
                XCTAssertEqual(export.frame, position)
                strip.swipeRight()
            }
            let docked = landscape && UIDevice.current.userInterfaceIdiom == .pad
            XCTAssertEqual(app.buttons["Project media"].exists, docked)
            XCTAssertTrue(app.buttons["Layout"].exists)
            XCTAssertTrue(app.buttons["Effects"].exists)
            XCTAssertTrue(app.buttons["Effect Controls"].exists)
            if landscape && !docked {
                let timeline = app.buttons["Timeline"].frame
                let transport = play.frame
                XCTAssertTrue(transport.maxX <= timeline.minX || timeline.maxX <= transport.minX)
            }
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = landscape ? "Editor landscape" : "Editor portrait"
            shot.lifetime = .keepAlways
            add(shot)

            let clips = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'editor.clip.' AND label BEGINSWITH 'Red'"))
            let first = clips.firstMatch
            guard first.waitForExistence(timeout: 5) else {
                XCTFail("No demo clip visible")
                return
            }
            let tabs = [docked ? "Project" : "Timeline", "Effects", "Effect Controls"]
            if first.isSelected { first.tap() }
            XCTAssertFalse(first.isSelected)
            let frames = tabs.map { app.buttons[$0].frame }
            first.tap()
            XCTAssertTrue(first.isSelected)
            for (name, previous) in zip(tabs, frames) {
                let tab = app.buttons[name]
                XCTAssertEqual(tab.frame.minX, previous.minX, accuracy: 1)
                XCTAssertEqual(tab.frame.width, previous.width, accuracy: 1)
            }
            let selected = XCTAttachment(screenshot: app.screenshot())
            selected.name = landscape ? "Selected clip landscape" : "Selected clip portrait"
            selected.lifetime = .keepAlways
            add(selected)
            let playFrame = play.frame
            for name in ["Effects", "Effect Controls"] {
                XCTAssertTrue(app.buttons[name].isHittable)
                app.buttons[name].tap()
                let motion = app.buttons.matching(NSPredicate(
                    format: "label == 'Open motion controls' OR label == 'Zoom in'"
                )).firstMatch
                let expected = name == "Effects" ? motion : app.buttons["Motion settings"]
                XCTAssertTrue(expected.waitForExistence(timeout: 4))
                XCTAssertFalse(app.buttons["Combine effects tabs"].exists)
                XCTAssertEqual(play.frame.minX, playFrame.minX, accuracy: 1)
                XCTAssertEqual(play.frame.minY, playFrame.minY, accuracy: 1)
                for (title, old) in zip(tabs, frames) {
                    let tab = app.buttons[title]
                    XCTAssertEqual(tab.frame.minX, old.minX, accuracy: 1)
                    XCTAssertEqual(tab.frame.width, old.width, accuracy: 1)
                    XCTAssertEqual(tab.isSelected, title == name)
                }
                let panel = XCTAttachment(screenshot: app.screenshot())
                panel.name = name + (landscape ? " landscape" : " portrait")
                panel.lifetime = .keepAlways
                add(panel)
            }
            app.buttons[docked ? "Project" : "Timeline"].tap()
        }
    }
}
