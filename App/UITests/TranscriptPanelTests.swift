import UIKit
import XCTest

final class TranscriptPanelTests: XCTestCase {
    @MainActor
    func testSpeechPrivacyFollowsSourceAndAutoCaptionsWithoutListening() {
        continueAfterFailure = false
        let app = openTranscript(["-demo"])
        let privacy = app.switches["transcript.onDeviceOnly"]
        let guidance = app.staticTexts["transcript.privacy"]
        XCTAssertTrue(privacy.waitForHittable())
        let original = privacy.value as? String
        if original == "0" { privacy.tap() }
        let local = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'stays on this device'"),
                                               object: guidance)
        XCTAssertEqual(XCTWaiter.wait(for: [local], timeout: 5), .completed)
        app.buttons["Transcript source"].tap()
        app.buttons["Tone"].tap()
        XCTAssertTrue(app.staticTexts["Choose a passage to insert"].appears(within: 5))
        XCTAssertEqual(privacy.value as? String, "1")
        XCTAssertTrue(app.buttons["Speech language"].exists)
        capture(app, "On-device transcription choices")
        XCTAssertTrue(privacy.waitForHittable())
        privacy.tap()
        let off = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '0'"), object: privacy)
        let server = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS 'on its servers' AND label CONTAINS 'outside the timeline'"),
            object: guidance)
        XCTAssertEqual(XCTWaiter.wait(for: [off, server], timeout: 5), .completed)
        app.buttons["Close"].firstMatch.tap()
        app.buttons["Auto captions"].tap()
        let shared = app.switches["captions.onDeviceOnly"]
        XCTAssertTrue(shared.appears(within: 5))
        XCTAssertEqual(shared.value as? String, "0")
        if original == "1" { shared.tap() }
    }

    @MainActor
    func testTranscriptAndPauseSettingsBeforeSpeechAccess() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        defer { device.orientation = original }

        let app = openTranscript(["-demo"])
        XCTAssertTrue(app.buttons["Transcribe"].appears(within: 5))
        let guidance = app.staticTexts["Select words, then choose Assign speaker in Word options to label the voices."]
        XCTAssertTrue(guidance.appears(within: 5))
        XCTAssertFalse(app.buttons["Word options"].exists)
        capture(app, "Transcribe timeline")
        app.buttons["Auto censor"].tap()
        XCTAssertTrue(app.buttons["Apply"].waitForExistence(timeout: 5))
        capture(app, "Auto censor review")
        let include = app.textFields["censor.include"]
        XCTAssertTrue(include.waitForHittable())
        include.tap()
        include.typeText("demo")
        let hide = app.buttons["censor.hideKeyboard"]
        XCTAssertTrue(hide.waitForHittable())
        hide.tap()
        XCTAssertTrue(hide.waitForNonExistence(timeout: 3))
        XCTAssertEqual((include.value as? String)?.lowercased(), "demo")
        let close = app.buttons["censor.close"]
        XCTAssertTrue(close.waitForHittable())
        close.tap()
        app.buttons["Transcript source"].tap()
        app.buttons["Tone"].tap()
        XCTAssertTrue(app.staticTexts["Choose a passage to insert"].waitForExistence(timeout: 5))
        capture(app, "Transcribe source file")
        app.buttons["Remove fillers and pauses"].tap()
        XCTAssertTrue(app.buttons["Preview cuts"].waitForExistence(timeout: 5))
        capture(app, "Review filler words and pauses")
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Transcribe"].appears(within: 5))
    }

    #if DEBUG
    @MainActor
    func testCensorKeepAndSkipNeverScheduleAReplacement() {
        continueAfterFailure = false
        let app = openTranscript(["-demo", "-demoSpeakers"])
        let open = app.buttons["Auto censor"]
        let apply = app.buttons["Apply"]
        let menu = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Treatment for hear,'")).firstMatch
        func review() {
            XCTAssertTrue(open.waitForHittable())
            open.tap()
            let words = app.textFields["censor.include"]
            XCTAssertTrue(words.waitForHittable())
            words.tap()
            words.typeText("hear")
            let hide = app.buttons["censor.hideKeyboard"]
            XCTAssertTrue(hide.waitForHittable())
            hide.tap()
            XCTAssertTrue(hide.waitForNonExistence(timeout: 3))
            let list = app.scrollViews["censor.review"]
            XCTAssertTrue(list.appears(within: 5))
            for _ in 0..<4 {
                if menu.waitForHittable(timeout: 1, within: list.frame) { break }
                list.swipeUp()
            }
            XCTAssertTrue(menu.waitForHittable(within: list.frame))
            XCTAssertTrue(menu.label.contains("Stream 1"))
            assertMinimumTouchTarget(menu)
        }
        review()
        menu.tap()
        XCTAssertTrue(app.buttons["Skip"].waitForHittable())
        app.buttons["Skip"].tap()
        XCTAssertTrue(menu.waitForHittable())
        XCTAssertFalse(apply.isEnabled)
        menu.tap()
        XCTAssertTrue(app.buttons["Mute"].waitForHittable())
        app.buttons["Mute"].tap()
        XCTAssertTrue(apply.waitForHittable())
        apply.tap()
        XCTAssertTrue(app.buttons["censor.close"].waitForNonExistence(timeout: 10))
        review()
        XCTAssertFalse(apply.isEnabled)
        XCTAssertTrue(app.staticTexts["Current · Mute"].appears(within: 5))
        capture(app, "Keep existing mute")
        menu.tap()
        XCTAssertTrue(app.buttons["Keep existing edits"].waitForHittable())
        app.buttons["Keep existing edits"].tap()
        XCTAssertTrue(menu.waitForHittable())
        XCTAssertFalse(apply.isEnabled)
    }

    @MainActor
    func testSearchSurvivesKeyboardDismissalAndCloseReturnsToHomeBar() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let previous = device.orientation
        device.orientation = .portrait
        defer { device.orientation = previous }
        let app = openTranscript(["-demo", "-demoSpeakers", "-UIPreferredContentSizeCategoryName",
                                  "UICTContentSizeCategoryAccessibilityM"])
        let field = app.textFields["Find words"]
        XCTAssertTrue(field.waitForHittable())
        field.tap()
        field.typeText("you hear")
        let hide = app.buttons["transcript.hideKeyboard"]
        XCTAssertTrue(hide.waitForHittable())
        hide.tap()
        XCTAssertTrue(hide.waitForNonExistence(timeout: 3))
        XCTAssertEqual((field.value as? String)?.lowercased(), "you hear")
        XCTAssertTrue(app.buttons["Review matches"].appears(within: 5))
        device.orientation = .landscapeLeft
        let close = app.buttons["Close"].firstMatch
        XCTAssertTrue(close.waitForHittable())
        XCTAssertEqual((field.value as? String)?.lowercased(), "you hear")
        capture(app, "Short transcript with large text")
        close.tap()
        let home = app.buttons["Back to projects"]
        XCTAssertTrue(home.waitForHittable())
        home.tap()
        XCTAssertTrue(app.buttons["Open Demo"].appears(within: 10))
    }

    @MainActor
    func testReviewPhraseWithoutDeletingUncheckedWords() {
        continueAfterFailure = false
        let app = openTranscript(["-demo", "-demoSpeakers"])
        let search = app.textFields["Find words"]
        XCTAssertTrue(search.appears(within: 5))
        search.tap()
        search.typeText("you hear\n")
        let review = app.buttons["Review matches"]
        XCTAssertTrue(review.appears(within: 5))
        review.tap()
        let hit = app.buttons["transcript.match.1"]
        XCTAssertTrue(hit.appears(within: 5))
        XCTAssertFalse(app.buttons["Delete selected"].isEnabled)
        hit.tap()
        XCTAssertTrue(app.buttons["Delete selected"].isEnabled)
        app.buttons["Leave gaps"].tap()
        XCTAssertTrue(app.buttons["Lift selected"].exists)
        capture(app, "Review phrase cuts and timing")
        hit.tap()
        XCTAssertFalse(app.buttons["Lift selected"].isEnabled)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.staticTexts["2 selected"].appears(within: 5))
    }

    @MainActor
    func testReviewAndRestoreUnlabelledSpeaker() {
        continueAfterFailure = false
        let app = openTranscript(["-demo", "-demoSpeakers"])
        let review = app.buttons["Review speakers"]
        XCTAssertTrue(review.appears(within: 5))
        review.tap()
        XCTAssertTrue(app.staticTexts["4 selected"].appears(within: 5))
        app.buttons["Next speaker passage"].tap()
        XCTAssertTrue(app.staticTexts["3 selected"].appears(within: 5))
        app.buttons["Play speaker passage"].tap()
        // The entire reply can play while XCTest waits for the app to become idle.
        // A manual stop or failed play must not satisfy this completion check.
        let finished = NSPredicate(format: "label == 'Play speaker passage' AND value == 'Passage finished'")
        XCTAssertTrue(app.buttons.matching(finished).firstMatch.waitForExistence(timeout: 10))
        let clear = app.buttons["Clear speaker"]
        XCTAssertTrue(clear.waitForHittable())
        clear.tap()
        let confirmClear = app.alerts["Clear speaker?"].buttons["Clear"]
        XCTAssertTrue(confirmClear.waitForHittable())
        confirmClear.tap()
        let filter = app.buttons["Review unlabelled passages"]
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                                 object: filter)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 5), .completed)
        app.buttons["Previous speaker passage"].tap()
        XCTAssertTrue(app.staticTexts["4 selected"].appears(within: 5))
        filter.tap()
        XCTAssertTrue(app.staticTexts["3 selected"].waitForExistence(timeout: 5))
        capture(app, "Review unlabelled speaker passage")
        XCTAssertFalse(clear.isEnabled)
        app.buttons["Assign speaker"].tap()
        // UIKit can publish the menu buttons before it has activation points.
        // Wait for the menu contents, then let tap resolve the final hit point.
        let second = app.buttons["Speaker 2"].firstMatch
        XCTAssertTrue(second.appears(within: 5))
        XCTAssertTrue(app.buttons["New speaker"].firstMatch.appears(within: 5))
        XCTAssertTrue(second.isEnabled)
        second.tap()
        let confirmAssign = app.alerts["Assign Speaker 2?"].buttons["Assign"]
        XCTAssertTrue(confirmAssign.waitForHittable())
        confirmAssign.tap()
        let restored = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == false AND value == '0 unlabelled'"),
            object: filter)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 5), .completed)
        app.buttons["Close speaker review"].tap()
        XCTAssertTrue(review.appears(within: 5))
    }

    @MainActor
    func testFilterOverlappingWordTimesAndCheckOneVoiceWithoutEditingOthers() {
        continueAfterFailure = false
        let app = openTranscript(["-demo", "-demoSpeakers", "-demoSpeakerOverlap"])
        let review = app.buttons["Review speakers"]
        XCTAssertTrue(review.waitForHittable())
        review.tap()
        let pin = app.buttons["Pin voice example"]
        XCTAssertTrue(pin.waitForHittable())
        XCTAssertTrue(pin.isEnabled)
        pin.tap()
        let selected = app.buttons["Pin selected passage"]
        XCTAssertTrue(selected.waitForHittable())
        selected.tap()
        let example = app.buttons["Play voice example"]
        XCTAssertTrue(example.waitForHittable())
        XCTAssertTrue((example.value as? String)?.contains("Speaker 1") == true)
        let filter = app.buttons["Filter speaker passages"]
        XCTAssertTrue(filter.waitForHittable())
        filter.tap()
        let times = app.buttons["Overlapping word times (2)"].firstMatch
        XCTAssertTrue(times.waitForHittable())
        times.tap()
        XCTAssertTrue(app.staticTexts["Times overlap"].appears(within: 5))
        XCTAssertTrue(app.staticTexts["1 selected"].exists)
        let next = app.buttons["Next speaker passage"]
        next.tap()
        let reply = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS 'Speaker 2'"), object: next)
        XCTAssertEqual(XCTWaiter.wait(for: [reply], timeout: 5), .completed)
        example.tap()
        let finished = NSPredicate(format: "label == 'Play voice example' AND value == 'Example finished'")
        XCTAssertTrue(app.buttons.matching(finished).firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["1 selected"].exists)
        XCTAssertTrue((next.value as? String)?.contains("Speaker 2") == true)
        capture(app, "Compare overlapping words with pinned voice")
        app.buttons["Remove voice example"].tap()
        let compare = app.buttons["Choose voice example"]
        XCTAssertTrue(compare.waitForHittable())
        XCTAssertFalse(example.exists)
        compare.tap()
        let explain = app.buttons["Why can’t I pin this?"].firstMatch
        XCTAssertTrue(explain.waitForHittable())
        explain.tap()
        let reason = app.alerts["Can’t pin voice example"]
        XCTAssertTrue(reason.appears(within: 5))
        XCTAssertTrue(reason.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Word times overlap.'")).firstMatch.exists)
        reason.buttons["OK"].tap()
        XCTAssertTrue(compare.waitForHittable())
        XCTAssertTrue((next.value as? String)?.contains("Speaker 2") == true)
        compare.tap()
        let second = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Speaker 2 ·'")).firstMatch
        XCTAssertTrue(second.waitForHittable())
        second.tap()
        XCTAssertTrue(example.waitForHittable())
        XCTAssertTrue((example.value as? String)?.contains("Speaker 2") == true)
        app.buttons["Switch voice example"].tap()
        let first = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Speaker 1 ·'")).firstMatch
        XCTAssertTrue(first.waitForHittable())
        first.tap()
        XCTAssertTrue((example.value as? String)?.contains("Speaker 1") == true)
        let previous = app.buttons["Play previous voice example"]
        XCTAssertTrue(previous.waitForHittable())
        XCTAssertTrue((previous.value as? String)?.contains("Speaker 2") == true)
        previous.tap()
        XCTAssertTrue(example.waitForHittable())
        example.tap()
        XCTAssertTrue(previous.waitForHittable())
        XCTAssertTrue(app.staticTexts["1 selected"].exists)
        XCTAssertTrue((next.value as? String)?.contains("Speaker 2") == true)
        app.buttons["Remove voice example"].tap()
        XCTAssertTrue(compare.waitForHittable())
        XCTAssertFalse(previous.exists)
        app.buttons["Clear speaker"].tap()
        let alert = app.alerts["Clear speaker?"]
        XCTAssertTrue(alert.appears(within: 5))
        let scope = NSPredicate(format: "label CONTAINS 'Word times overlap' AND label CONTAINS '1 source word in 1 recording'")
        XCTAssertTrue(alert.staticTexts.matching(scope).firstMatch.exists)
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(filter.waitForHittable())
        filter.tap()
        let firstVoice = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Speaker 1 ·' AND label CONTAINS 'Tone'")).firstMatch
        XCTAssertTrue(firstVoice.waitForHittable())
        firstVoice.tap()
        XCTAssertTrue(app.staticTexts["3 selected"].appears(within: 5))
        next.tap()
        XCTAssertTrue(app.staticTexts["1 selected"].appears(within: 5))
        XCTAssertTrue((next.value as? String)?.contains("Speaker 1") == true)
        next.tap()
        XCTAssertTrue(app.staticTexts["3 selected"].appears(within: 5))
    }

    @MainActor
    func testReviewSourceRecordingShowsScopeBeforeClearing() {
        continueAfterFailure = false
        let app = openTranscript(["-demo", "-demoSpeakers"])
        let source = app.buttons["Transcript source"]
        XCTAssertTrue(source.waitForHittable())
        source.tap()
        app.buttons["Tone"].tap()
        XCTAssertTrue(app.buttons["Retranscribe"].appears(within: 5))
        let review = app.buttons["Review speakers"]
        XCTAssertTrue(review.waitForHittable())
        review.tap()
        XCTAssertTrue(app.staticTexts["4 selected"].appears(within: 5))
        app.buttons["Play speaker passage"].tap()
        let finished = NSPredicate(format: "label == 'Play speaker passage' AND value == 'Passage finished'")
        XCTAssertTrue(app.buttons.matching(finished).firstMatch.waitForExistence(timeout: 10))
        app.buttons["Clear speaker"].tap()
        let alert = app.alerts["Clear speaker?"]
        XCTAssertTrue(alert.appears(within: 5))
        let scope = NSPredicate(format: "label CONTAINS '4 source words in 1 recording' AND label CONTAINS '4 word appearances'")
        XCTAssertTrue(alert.staticTexts.matching(scope).firstMatch.exists)
        capture(app, "Review source speaker scope")
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(app.staticTexts["4 selected"].exists)
    }

    @MainActor
    func testCorrectSpeakerForSelectedParagraph() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        defer { device.orientation = original }
        let app = openTranscript(["-demo", "-demoSpeakers"])
        let options = app.buttons["Word options"]
        func selectParagraph(_ count: Int) {
            let search = app.textFields["Find words"]
            XCTAssertTrue(search.appears(within: 5))
            search.tap()
            search.typeText("hear\n")
            XCTAssertTrue(app.staticTexts["1 selected"].appears(within: 5))
            options.tap()
            app.buttons["Select paragraph"].tap()
            XCTAssertTrue(app.staticTexts["\(count) selected"].appears(within: 5))
        }

        selectParagraph(4)
        for action in ["Cancel", "Assign"] {
            options.tap()
            app.buttons["Assign speaker"].tap()
            XCTAssertTrue(app.buttons["Speaker 1"].appears(within: 5))
            XCTAssertTrue(app.buttons["Speaker 2"].exists)
            if action == "Cancel" { capture(app, "Choose a numbered speaker") }
            app.buttons["Speaker 2"].tap()
            let alert = app.alerts["Assign Speaker 2?"]
            XCTAssertTrue(alert.appears(within: 5))
            alert.buttons[action].tap()
            XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
            if action == "Cancel" { XCTAssertTrue(app.staticTexts["4 selected"].exists) }
        }
        // The corrected first paragraph now belongs to the same speaker as the reply.
        XCTAssertTrue(options.waitForNonExistence(timeout: 5))
        selectParagraph(7)
        capture(app, "Corrected speaker paragraph")
    }
    #endif

    @MainActor
    private func openTranscript(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = arguments
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        app.buttons["Layout"].tap()
        app.buttons["Transcript"].tap()
        return app
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
