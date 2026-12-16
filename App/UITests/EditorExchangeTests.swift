import UIKit
import XCTest

final class EditorExchangeTests: XCTestCase {
    @MainActor
    func testPreparePremiereTimelineFromPalette() {
        preparePremiere(includeMedia: false)
    }

    @MainActor
    func testSharingOriginalMediaRequiresReview() {
        preparePremiere(includeMedia: true)
    }

    @MainActor
    private func preparePremiere(includeMedia: Bool) {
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
        app.buttons["Layout"].tap()
        app.buttons["Command palette"].tap()
        let search = app.textFields["commands.search"]
        XCTAssertTrue(search.appears(within: 5))
        search.tap()
        search.typeText("Premiere")
        let command = app.buttons["command.file.exportPremiereXML"]
        XCTAssertTrue(command.appears(within: 5))
        command.tap()

        let format = NSPredicate(format: "label CONTAINS %@ OR value == %@", "Premiere Pro (XML)", "Premiere Pro (XML)")
        XCTAssertTrue(app.descendants(matching: .any).matching(format).firstMatch.appears(within: 5))
        let option = app.buttons[includeMedia ? "exchange.all" : "exchange.none"]
        XCTAssertTrue(option.appears(within: 5))
        if !option.isHittable { app.swipeUp() }
        option.tap()
        let choices = XCTAttachment(screenshot: app.screenshot())
        choices.name = "Choose media for Premiere Pro"
        choices.lifetime = .keepAlways
        add(choices)
        let prepare = app.buttons["exchange.prepare"]
        XCTAssertTrue(prepare.appears(within: 5))
        if !prepare.isHittable { app.swipeUp() }
        prepare.tap()
        let share = app.buttons["exchange.share"]
        XCTAssertTrue(share.waitForExistence(timeout: 30))
        if includeMedia {
            XCTAssertFalse(share.isEnabled)
            let consent = app.switches["exchange.consent"].firstMatch
            XCTAssertTrue(consent.waitForExistence(timeout: 5))
            if !consent.isHittable { app.swipeDown() }
            XCTAssertTrue(consent.waitForHittable())
            consent.tap()
            let allowed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: share)
            XCTAssertEqual(XCTWaiter.wait(for: [allowed], timeout: 5), .completed)
        }
        XCTAssertTrue(share.isEnabled)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Premiere Pro XML timeline ready to share"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
