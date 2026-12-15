import UIKit
import XCTest

final class ProjectBarTests: XCTestCase {
    @MainActor
    func testProjectActionsStayAboveThePanels() throws {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        defer { device.orientation = original }
        device.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let home = app.buttons["Back to projects"]
        let captions = app.buttons["Auto captions"]
        let layout = app.buttons["Layout"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: home)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        func checkBar() {
            for control in [home, captions, layout] {
                XCTAssertTrue(control.isHittable)
                XCTAssertGreaterThanOrEqual(control.frame.width, 44)
                XCTAssertGreaterThanOrEqual(control.frame.height, 44)
                XCTAssertEqual(control.frame.midY, home.frame.midY, accuracy: 2)
            }
            XCTAssertLessThan(home.frame.maxX, captions.frame.minX)
        }

        layout.tap()
        app.buttons["Restore layout"].tap()
        checkBar()
        app.buttons["Show media browser"].tap()
        XCTAssertTrue(app.buttons["Project media"].waitForExistence(timeout: 4))
        checkBar()
        app.buttons["Show preview"].tap()
        device.orientation = .landscapeLeft
        let landscape = XCTNSPredicateExpectation(predicate: NSPredicate { object, _ in
            guard let window = object as? XCUIElement else { return false }
            return window.frame.width > window.frame.height
        }, object: app.windows.firstMatch)
        XCTAssertEqual(XCTWaiter.wait(for: [landscape], timeout: 5), .completed)
        checkBar()
        let left = home.frame.minX
        if UIDevice.current.userInterfaceIdiom == .pad {
            layout.tap()
            app.buttons["Arrange panels"].tap()
            app.buttons["Program panel menu"].tap()
            app.buttons["Float Program"].tap()
            XCTAssertTrue(app.buttons["Dock Program"].waitForExistence(timeout: 4))
        } else {
            app.buttons["Effects"].tap()
        }
        checkBar()
        XCTAssertEqual(home.frame.minX, left, accuracy: 2)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Fixed project bar above the workspace"
        shot.lifetime = .keepAlways
        add(shot)
        layout.tap()
        app.buttons["Restore layout"].tap()
    }
}
