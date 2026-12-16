import UIKit
import XCTest

final class AutoCaptionTests: XCTestCase {
    @MainActor
    private func openDemoCaptions(_ arguments: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo"] + arguments
        app.launch()
        let captions = app.buttons["Auto captions"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: captions)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        captions.tap()
        XCTAssertTrue(app.buttons["Generate captions"].appears(within: 5))
        return app
    }

    @MainActor
    private func clearLanguageSearch(in app: XCUIApplication) {
        // The results list rebuilds after typing while the keyboard is settling.
        // Resolve the header action by its own ID, independent of system clear icons.
        let clear = app.buttons["captions.clearLanguageSearch"].firstMatch
        XCTAssertTrue(clear.waitForHittable(timeout: 12))
        XCTAssertEqual(clear.label, "Clear language search")
        assertMinimumTouchTarget(clear)
        clear.tap()
        XCTAssertTrue(clear.waitForNonExistence(timeout: 10))
    }

    @MainActor
    func testReviewPossibleGapsAndReturnToListeningSettingsWithoutRecording() {
        let app = openDemoCaptions(["-demoCaptionGaps"])
        let review = app.buttons["captions.reviewGaps"]
        XCTAssertTrue(review.waitForHittable())
        review.tap()
        let first = app.buttons["captions.gap.00:00:01:00"]
        XCTAssertTrue(first.waitForHittable())
        assertMinimumTouchTarget(first)
        capture("Review possible gaps in Auto captions", in: app)
        app.buttons["Change listening settings"].tap()
        XCTAssertTrue(review.waitForHittable())
        review.tap()
        XCTAssertTrue(first.waitForHittable())
        first.tap()
        let clock = app.staticTexts["editor.timecode"].firstMatch
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '00:00:01:00'"), object: clock)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 5), .completed)
        let captions = app.buttons["Auto captions"]
        XCTAssertTrue(captions.waitForHittable())
        captions.tap()
        XCTAssertTrue(review.waitForHittable())
        review.tap()
        let second = app.buttons["captions.gap.00:00:05:00"]
        XCTAssertTrue(second.waitForHittable())
        let listen = app.buttons["captions.listen.00:00:01:00"]
        let checked = app.buttons["captions.checked.00:00:01:00"]
        XCTAssertTrue(listen.waitForHittable())
        assertMinimumTouchTarget(listen)
        XCTAssertEqual(listen.label, "Listen to timeline mix at 00:00:01:00")
        listen.tap()
        // Checking the reminder ends any audition and keeps the other
        // range available even if the simulator decoded the sample slowly.
        XCTAssertTrue(checked.waitForHittable())
        assertMinimumTouchTarget(checked)
        checked.tap()
        XCTAssertTrue(first.waitForNonExistence(timeout: 5))
        XCTAssertTrue(second.waitForHittable())
        app.buttons["Change listening settings"].tap()
        XCTAssertTrue(review.waitForHittable())
        review.tap()
        XCTAssertTrue(second.waitForHittable())
        XCTAssertFalse(first.exists)
    }

    @MainActor
    func testPrivacySettingAndSpeakerModeWithoutSpeechAccess() {
        let app = openDemoCaptions()
        let privacy = app.switches["captions.onDeviceOnly"]
        let source = app.buttons["captions.source"]
        revealCaptionRow(privacy, in: app)
        let initial = privacy.value as? String
        if initial == "0" { privacy.tap() }
        XCTAssertEqual(privacy.value as? String, "1")
        capture("Private timeline transcription", in: app)
        privacy.tap()
        XCTAssertTrue(app.staticTexts["captions.guidance"].label.contains("Apple may process audio"))
        source.tap()
        app.buttons["Detect speakers"].tap()
        XCTAssertFalse(privacy.exists)
        XCTAssertTrue(app.staticTexts["captions.guidance"].label.contains("Speech stays on this device"))
        source.tap()
        app.buttons["Timeline audio"].tap()
        XCTAssertEqual(privacy.value as? String, "0")
        if initial == "1" { privacy.tap() }
    }

    @MainActor
    func testCaptionSourcesBeforeAskingForSpeechAccess() {
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = .portrait
        defer { device.orientation = original }

        let app = openDemoCaptions()
        let source = app.buttons["captions.source"]
        let listen = app.buttons["captions.listen"]
        let language = app.buttons["Spoken language"]
        let generate = app.buttons["Generate captions"]
        XCTAssertEqual(source.value as? String, "Timeline audio")
        XCTAssertEqual(listen.value as? String, "Automatic")
        XCTAssertTrue(language.exists)
        XCTAssertTrue(generate.isEnabled)
        listen.tap()
        let mix = app.buttons["Full mix"]
        XCTAssertTrue(mix.appears(within: 5))
        XCTAssertTrue(app.buttons["Automatic"].isEnabled)
        capture("Caption audio track choices", in: app)
        mix.tap()
        XCTAssertEqual(listen.value as? String, "Full mix")

        source.tap()
        let detect = app.buttons["Detect speakers"]
        XCTAssertTrue(detect.appears(within: 5))
        XCTAssertTrue(detect.isEnabled)
        capture("Caption sources and speaker detection availability", in: app)

        detect.tap()
        let detectAndGenerate = app.buttons["Detect & generate captions"]
        XCTAssertTrue(detectAndGenerate.appears(within: 5))
        XCTAssertTrue(detectAndGenerate.isEnabled)
        XCTAssertTrue(detectAndGenerate.waitForHittable())
        XCTAssertGreaterThanOrEqual(detectAndGenerate.frame.height, 44)
        let guidance = app.staticTexts["captions.guidance"].label
        XCTAssertTrue(guidance.contains("Experimental"))
        XCTAssertTrue(guidance.contains("Speech stays on this device"))
        XCTAssertEqual(source.value as? String, "Detect speakers")
        XCTAssertFalse(listen.exists)
        XCTAssertTrue(language.exists)
        capture("On-device voice grouping", in: app)

        XCTAssertTrue(language.waitForHittable(timeout: 10))
        let selectedLanguage = language.value as? String
        language.tap()
        let search = app.textFields["captions.languageSearch"]
        XCTAssertTrue(search.waitForHittable())
        search.tap()
        search.typeText("zzzz")
        clearLanguageSearch(in: app)
        capture("Spoken language search", in: app)
        let back = app.buttons["Back to auto captions"]
        XCTAssertTrue(back.waitForHittable())
        back.tap()
        XCTAssertTrue(source.waitForHittable())
        XCTAssertFalse(search.exists)
        XCTAssertEqual(language.value as? String, selectedLanguage)
        XCTAssertEqual(source.value as? String, "Detect speakers")
        source.tap()
        app.buttons["Labelled transcript"].tap()
        XCTAssertTrue(language.waitForNonExistence(timeout: 5))
        XCTAssertFalse(detectAndGenerate.exists)
        XCTAssertFalse(listen.exists)
        XCTAssertEqual(source.value as? String, "Labelled transcript")
        XCTAssertTrue(app.staticTexts["captions.guidance"].label.contains("Timeline audio to listen again"))
        capture("Captions from a labelled transcript", in: app)

        // The demo has no transcript. This option should explain why without listening to audio.
        generate.tap()
        let alert = app.alerts["Captions unavailable"]
        XCTAssertTrue(alert.appears(within: 5))
        alert.buttons["OK"].tap()
        XCTAssertTrue(generate.appears(within: 5))
        XCTAssertTrue(generate.isEnabled)
        XCTAssertEqual(source.value as? String, "Labelled transcript")

        source.tap()
        app.buttons["Timeline audio"].tap()
        XCTAssertTrue(language.appears(within: 5))
        XCTAssertEqual(listen.value as? String, "Full mix")
        XCTAssertTrue(generate.isEnabled)
        app.buttons["Close"].tap()
    }

    #if DEBUG
    @MainActor
    func testDraftReviewKeepsNextLineAcrossDismissAndSeeksWithoutConfirming() {
        let app = openDemoCaptions(["-demoCaptionDrafts"])
        let review = app.buttons["captions.reviewGaps"]
        XCTAssertTrue(review.waitForHittable(timeout: 10))
        review.tap()
        let first = app.buttons["captions.draft.00:00:01:00"]
        XCTAssertTrue(first.waitForHittable(timeout: 10))
        XCTAssertTrue(first.label.contains("Here we go."))
        assertMinimumTouchTarget(first)
        capture("Unconfirmed captions and review", in: app)
        first.tap()
        let confirm = app.buttons["captions.confirmDraft"]
        XCTAssertTrue(confirm.waitForHittable(timeout: 10))
        let listen = app.buttons["captions.listen.00:00:01:00"]
        XCTAssertTrue(listen.waitForHittable())
        assertMinimumTouchTarget(listen)
        XCTAssertEqual(confirm.label, "Keep wording")
        assertMinimumTouchTarget(confirm)
        confirm.tap()
        XCTAssertTrue(first.waitForNonExistence(timeout: 10))
        let second = app.buttons["captions.draft.00:00:05:00"]
        XCTAssertTrue(second.waitForHittable())
        XCTAssertTrue(second.label.contains("Check **** now."))
        second.tap()
        let seek = app.buttons["Go to line on timeline"]
        XCTAssertTrue(seek.waitForHittable(timeout: 10))
        seek.tap()
        let clock = app.staticTexts["editor.timecode"].firstMatch
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '00:00:05:00'"), object: clock)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 10), .completed)
        let reopen = app.buttons["Auto captions"]
        XCTAssertTrue(reopen.waitForHittable(timeout: 10))
        reopen.tap()
        XCTAssertTrue(review.waitForHittable(timeout: 10))
        review.tap()
        XCTAssertTrue(second.waitForHittable(timeout: 10))
        XCTAssertFalse(first.exists)
    }

    @MainActor
    func testLargeTextLanguageChangePreservesPrivateDetectionAndDismisses() {
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = .portrait
        defer { device.orientation = original }

        let app = openDemoCaptions(["-demoCaptionLanguages", "-UIPreferredContentSizeCategoryName",
                                    "UICTContentSizeCategoryAccessibilityXXL"])
        let source = app.buttons["captions.source"]
        XCTAssertTrue(source.waitForHittable())
        source.tap()
        app.buttons["Detect speakers"].tap()
        let generate = app.buttons["Detect & generate captions"]
        XCTAssertTrue(generate.waitForHittable())
        assertMinimumTouchTarget(generate)
        let language = app.buttons["Spoken language"]
        XCTAssertTrue(language.waitForHittable())
        XCTAssertEqual(language.value as? String, "English")
        language.tap()

        let search = app.textFields["captions.languageSearch"]
        XCTAssertTrue(search.waitForHittable())
        search.tap()
        search.typeText("fr_ca\n")
        let server = app.buttons["captions.language.fr-CA"]
        let local = app.buttons["captions.language.fr-FR"]
        XCTAssertTrue(server.appears(within: 5))
        XCTAssertFalse(server.isEnabled)
        XCTAssertFalse(local.exists)
        clearLanguageSearch(in: app)
        search.tap()
        search.typeText("fr_fr\n")
        XCTAssertTrue(server.waitForNonExistence(timeout: 5))
        XCTAssertTrue(local.waitForHittable())
        assertMinimumTouchTarget(local)
        local.tap()
        XCTAssertTrue(search.waitForNonExistence(timeout: 5))
        XCTAssertEqual(language.value as? String, "French (France)")
        XCTAssertEqual(source.value as? String, "Detect speakers")
        XCTAssertFalse(app.switches["captions.onDeviceOnly"].exists)
        XCTAssertTrue(generate.waitForHittable())
        capture("Changed on-device language at large text", in: app)
        let close = app.buttons["Close"].firstMatch
        XCTAssertTrue(close.waitForHittable())
        close.tap()
        XCTAssertTrue(generate.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Back to projects"].waitForHittable())
    }

    @MainActor
    func testSeparateStereoMicrophonesAreOptInAndOnlyForSpeakerLabels() {
        let app = openDemoCaptions(["-demoStereoMics"])
        let source = app.buttons["captions.source"]
        let split = app.switches["captions.splitStereo"].firstMatch
        XCTAssertFalse(split.exists)
        source.tap()
        app.buttons["Detect speakers"].tap()
        revealCaptionRow(split, in: app, action: "Detect & generate captions")
        XCTAssertEqual(split.value as? String, "0")
        XCTAssertFalse(app.buttons["captions.microphones"].exists)
        split.tap()
        XCTAssertEqual(split.value as? String, "1")
        capture("Stereo microphone labels", in: app)
        source.tap()
        app.buttons["Timeline audio"].tap()
        XCTAssertTrue(split.waitForNonExistence(timeout: 5))
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Auto captions"].waitForHittable())
        app.buttons["Auto captions"].tap()
        source.tap()
        app.buttons["Detect speakers"].tap()
        revealCaptionRow(split, in: app, action: "Detect & generate captions")
        XCTAssertEqual(split.value as? String, "0")
    }

    @MainActor
    func testMicrophonesBeforeSpeechAccessAndSavedTranscriptLock() {
        let app = openDemoCaptions(["-demoMicrophones"])
        let microphones = app.buttons["captions.microphones"]
        XCTAssertFalse(microphones.exists)
        app.buttons["captions.source"].tap()
        app.buttons["Detect speakers"].tap()
        XCTAssertTrue(microphones.appears(within: 5))
        XCTAssertEqual(microphones.value as? String, "Automatic")
        revealCaptionRow(microphones, in: app, action: "Detect & generate captions")
        XCTAssertGreaterThanOrEqual(microphones.frame.height, 44)
        microphones.tap()
        let guest = app.buttons["2 · Guest mic"]
        XCTAssertTrue(guest.appears(within: 5))
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", "1 · Host mic")).count, 1)
        capture("Speaker microphone selection", in: app)
        guest.tap()
        XCTAssertTrue(guest.waitForNonExistence(timeout: 5))
        XCTAssertEqual(microphones.value as? String, "1 selected")
        XCTAssertFalse(app.switches["captions.splitStereo"].firstMatch.exists)
        microphones.tap()
        let host = app.buttons["1 · Host mic"]
        XCTAssertTrue(host.appears(within: 5))
        XCTAssertFalse(host.isEnabled)
        app.buttons["Automatic"].tap()
        XCTAssertTrue(host.waitForNonExistence(timeout: 5))
        XCTAssertEqual(microphones.value as? String, "Automatic")

        app.terminate()
        let saved = openDemoCaptions(["-demoMicrophones", "-demoSpeakers"])
        saved.buttons["captions.source"].tap()
        saved.buttons["Detect speakers"].tap()
        let locked = saved.buttons["captions.microphones"]
        revealCaptionRow(locked, in: saved, action: "Detect & generate captions")
        XCTAssertEqual(locked.value as? String, "Saved")
        XCTAssertFalse(saved.buttons["Spoken language"].exists)
        locked.tap()
        XCTAssertTrue(saved.descendants(matching: .any)["Saved · Automatic"].firstMatch.appears(within: 5))
        XCTAssertFalse(saved.buttons["1 · Host mic"].exists)
    }

    @MainActor
    func testGeneratingTheSameTranscriptTwiceKeepsTheOriginal() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-demoSpeakers"]
        app.launch()
        let button = app.buttons["Auto captions"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: button)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        button.tap()
        app.buttons["captions.source"].tap()
        app.buttons["Detect speakers"].tap()
        XCTAssertTrue(app.buttons["Detect & generate captions"].appears(within: 5))
        XCTAssertFalse(app.buttons["Spoken language"].exists)
        XCTAssertTrue(app.staticTexts["captions.guidance"].label.contains("Uses saved words"))
        app.buttons["Close"].firstMatch.tap()
        func generate(existingTrack: Bool = false) {
            button.tap()
            if existingTrack { XCTAssertTrue(app.buttons["caption.speakers"].appears(within: 5)) }
            let source = app.buttons["captions.source"]
            revealCaptionRow(source, in: app)
            source.tap()
            app.buttons["Labelled transcript"].tap()
            app.buttons["Generate captions"].tap()
        }
        generate()
        XCTAssertTrue(app.buttons["Generate captions"].waitForNonExistence(timeout: 5))
        // Timeline clips are recycled outside the viewport. Headers exist for
        // every track, including duplicates named “Captions 2” or “Captions (en)”.
        let headers = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'track.' AND label BEGINSWITH[c] 'Captions' AND label ENDSWITH ' track controls'"
        ))
        XCTAssertTrue(headers.firstMatch.appears(within: 5))
        XCTAssertEqual(headers.count, 1)
        let originalTrack = headers.firstMatch.identifier
        let first = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'editor.clip.' AND label CONTAINS[c] ', Captions' AND label CONTAINS[c] 'Can'"
        )).firstMatch
        XCTAssertTrue(first.waitForHittable())
        let id = first.identifier
        let caption = app.buttons[id]
        if !caption.isSelected { caption.tap() }
        XCTAssertTrue(caption.isSelected)
        capture("Generated caption selected on the timeline", in: app)
        app.buttons["Undo"].tap()
        XCTAssertTrue(caption.waitForNonExistence(timeout: 5))
        XCTAssertTrue(headers.firstMatch.waitForNonExistence(timeout: 5))
        app.buttons["Redo"].tap()
        XCTAssertTrue(caption.waitForHittable())
        XCTAssertEqual(headers.count, 1)
        XCTAssertEqual(headers.firstMatch.identifier, originalTrack)
        generate(existingTrack: true)
        let keep = app.buttons["Keep existing tracks visible"]
        XCTAssertTrue(keep.waitForExistence(timeout: 5))
        capture("Review repeated caption generation", in: app)
        keep.tap()
        let alert = app.alerts["Captions unavailable"]
        XCTAssertTrue(alert.appears(within: 5))
        XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format: "label CONTAINS 'already exist'")).firstMatch.exists)
        alert.buttons["OK"].tap()
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(caption.waitForHittable())
        XCTAssertEqual(headers.count, 1)
        XCTAssertEqual(headers.firstMatch.identifier, originalTrack)
    }
    #endif

    @MainActor
    func testDemoCaptionStylesBeforeAskingForSpeechAccess() {
        let device = XCUIDevice.shared
        let original = device.orientation
        let tablet = UIDevice.current.userInterfaceIdiom == .pad
        device.orientation = tablet ? .landscapeLeft : .portrait
        defer { device.orientation = original }

        let app = openDemoCaptions()
        let generate = app.buttons["Generate captions"]
        XCTAssertTrue(app.buttons["Clean"].isSelected)
        XCTAssertTrue(generate.waitForHittable())
        XCTAssertGreaterThanOrEqual(generate.frame.height, 44)
        let close = app.buttons["Close"].firstMatch
        XCTAssertLessThan(generate.frame.maxY - close.frame.minY, 460)
        if tablet && app.frame.width >= 900 {
            // The action should occupy a small panel and leave the workspace visible.
            XCTAssertLessThan(generate.frame.width, app.frame.width * 0.55)
        }
        let boxed = app.buttons["Boxed"]
        revealNextCaptionPreset(boxed, in: app)
        boxed.tap()
        XCTAssertTrue(boxed.isSelected)
        capture("Auto captions style choices", in: app)
        app.buttons["Customize style"].tap()
        let apply = app.buttons["Apply"]
        XCTAssertTrue(apply.appears(within: 5))
        apply.tap()
        let custom = app.buttons["Edit custom style"]
        XCTAssertTrue(custom.appears(within: 5))
        XCTAssertTrue(custom.isSelected)
        XCTAssertFalse(boxed.isSelected)
        app.buttons["Close"].tap()
        XCTAssertTrue(app.buttons["Auto captions"].appears(within: 5))
    }

    @MainActor
    private func capture(_ name: String, in app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.editorScreenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
