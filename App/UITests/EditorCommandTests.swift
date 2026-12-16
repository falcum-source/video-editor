import UIKit
import XCTest

final class EditorCommandTests: XCTestCase {
    @MainActor
    func testInspectShortcutAndFindExport() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        defer { device.orientation = original }

        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        inspectShortcut(in: app)
        app.buttons["Layout"].tap()
        app.buttons["Command palette"].tap()
        let search = app.textFields["commands.search"]
        let media = app.buttons["command.file.import"]
        XCTAssertTrue(search.appears(within: 5))
        XCTAssertTrue(media.waitForExistence(timeout: 5))
        capture(app, "Command palette")
        search.tap()
        search.typeText("paste")
        XCTAssertTrue(app.descendants(matching: .any)["command.media.paste"].waitForExistence(timeout: 5))
        capture(app, "Paste clips or media in the command palette")
        app.buttons["Clear search"].tap()
        XCTAssertTrue(media.appears(within: 5))
        previewTimeCommand(in: app)

        search.tap()
        search.typeText("export")
        XCTAssertTrue(media.waitForNonExistence(timeout: 5))
        let export = app.buttons["command.file.export"]
        XCTAssertTrue(export.appears(within: 5))
        XCTAssertTrue(export.isEnabled)
        capture(app, "Find an export command")
        export.tap()
        XCTAssertTrue(app.buttons["Start export"].appears(within: 5))
    }

    @MainActor
    func testCutAndInsertFromPalette() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()

        let play = app.buttons["editor.play"]
        func playable(_ enabled: Bool) {
            let state = NSPredicate(format: "exists == true AND enabled == %@", NSNumber(value: enabled))
            let ready = XCTNSPredicateExpectation(predicate: state, object: play)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        }

        func choose(_ query: String, _ id: String) {
            app.buttons["Layout"].tap()
            app.buttons["Command palette"].tap()
            let search = app.textFields["commands.search"]
            XCTAssertTrue(search.appears(within: 5))
            search.tap()
            if id == "copy" {
                // A real selection is active. Shuttle, Space and Delete must all
                // edit the search field, leaving the selected clips available.
                search.typeText("copy jkl")
                search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 4))
                XCTAssertEqual(search.value as? String, query)
            } else {
                search.typeText(query)
            }
            let command = app.buttons["command.edit." + id]
            XCTAssertTrue(command.appears(within: 5))
            XCTAssertTrue(command.isEnabled)
            if id == "pasteInsert" { capture(app, "Insert copied clips") }
            command.tap()
            XCTAssertTrue(search.waitForNonExistence(timeout: 5))
        }

        playable(true)
        choose("select all", "selectAll")
        choose("copy", "copy")
        XCTAssertFalse(app.buttons["Undo"].isEnabled)
        choose("cut", "cut")
        playable(false)
        choose("paste insert", "pasteInsert")
        playable(true)
        app.buttons["Undo"].tap()
        playable(false)
        app.buttons["Undo"].tap()
        playable(true)
        XCTAssertFalse(app.buttons["Undo"].isEnabled)
    }

    @MainActor
    private func inspectShortcut(in app: XCUIApplication) {
        app.buttons["Layout"].tap()
        app.buttons["Keyboard shortcuts"].tap()
        let shortcut = app.buttons["shortcut.file.export"]
        XCTAssertTrue(shortcut.appears(within: 5))
        let previous = shortcut.value as? String
        capture(app, "Keyboard shortcuts")
        shortcut.tap()
        let assign = app.buttons["Assign shortcut"]
        XCTAssertTrue(assign.appears(within: 5))
        XCTAssertFalse(assign.isEnabled)
        capture(app, "Edit the export shortcut")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(assign.waitForNonExistence(timeout: 5))
        XCTAssertTrue(shortcut.appears(within: 5))
        XCTAssertEqual(shortcut.value as? String, previous)
        app.buttons["Done"].tap()
        XCTAssertTrue(shortcut.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Layout"].appears(within: 5))
    }

    @MainActor
    private func previewTimeCommand(in app: XCUIApplication) {
        let search = app.textFields["commands.search"]
        search.tap()
        search.typeText("playback.gototime")
        let goToTime = app.buttons["command.playback.goToTime"]
        XCTAssertTrue(goToTime.appears(within: 5))
        XCTAssertEqual(search.label, "Search commands")
        assertMinimumTouchTarget(goToTime)
        // Return opens the unique prompt without running an edit.
        search.typeText("\n")
        let seconds = app.textFields["commands.argument"]
        XCTAssertTrue(seconds.appears(within: 5))
        let run = app.buttons["Run"]
        XCTAssertTrue(run.appears(within: 5))
        XCTAssertFalse(run.isEnabled)
        seconds.tap()
        seconds.typeText("2")
        XCTAssertEqual(seconds.value as? String, "2")
        XCTAssertTrue(run.isEnabled)
        capture(app, "Go to time in seconds")
        app.buttons["Commands"].tap()
        let clear = app.buttons["Clear search"]
        XCTAssertTrue(clear.appears(within: 5))
        clear.tap()
        XCTAssertTrue(app.buttons["command.file.import"].appears(within: 5))
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
