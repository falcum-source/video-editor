import UIKit
import XCTest

final class EditorLayoutTests: XCTestCase {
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
                XCTAssertGreaterThanOrEqual(button.frame.width, 44, name)
                XCTAssertGreaterThanOrEqual(button.frame.height, 44, name)
            }
            XCTAssertEqual(app.staticTexts["Project media"].exists,
                           landscape && UIDevice.current.userInterfaceIdiom == .pad)
            let size = app.windows.firstMatch.frame.size
            if size.height >= 550 {
                XCTAssertTrue(app.staticTexts["Sequence"].exists)
                if landscape && UIDevice.current.userInterfaceIdiom == .pad && size.width >= 900 {
                    XCTAssertTrue(app.staticTexts["Clip details"].exists)
                } else if !landscape {
                    XCTAssertTrue(app.buttons["Clip details"].exists)
                }
            }
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = landscape ? "Editor landscape" : "Editor portrait"
            shot.lifetime = .keepAlways
            add(shot)

            if !landscape {
                let clips = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'editor.clip.'"))
                let first = clips.firstMatch
                XCTAssertTrue(first.waitForExistence(timeout: 5))
                let details = app.buttons["Clip details"]
                if !details.isEnabled { first.tap() }
                details.tap()
                XCTAssertTrue(app.buttons["Close details"].waitForExistence(timeout: 3))
                let timing = XCTAttachment(screenshot: app.screenshot())
                timing.name = "Selected clip timing"
                timing.lifetime = .keepAlways
                add(timing)
                app.buttons["Close details"].tap()
            }
        }
    }
}
