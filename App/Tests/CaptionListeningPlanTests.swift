import EditorCore
import XCTest
@testable import Editor

final class CaptionListeningPlanTests: XCTestCase {
    func testReviewedNestedTranscriptDoesNotTriggerRecognitionWhenChangingStyles() {
        for dialogue in [false, true] {
            for listen in [CaptionAudioChoice.automatic, .everything, .tracks([UUID()])] {
                let plan = CaptionListeningPlan(source: .nested, listening: listen, dialogue: dialogue)
                XCTAssertEqual(plan.source, .nested)
                XCTAssertTrue(plan.source.saved)
                XCTAssertEqual(plan.follow, dialogue)
                XCTAssertFalse(plan.needsSpeech(missing: true))
                XCTAssertFalse(plan.needsSpeech(missing: false))
            }
        }
    }

    func testAutomaticUsesOneLocalDetectionPassAndSkipsRecognitionForSavedWords() {
        let plan = CaptionListeningPlan(source: .audio, listening: .automatic, dialogue: true)
        XCTAssertEqual(plan.source, .detect)
        XCTAssertTrue(plan.requiresLocal)
        XCTAssertTrue(plan.follow)
        XCTAssertTrue(plan.needsSpeech(missing: true))
        XCTAssertFalse(plan.needsSpeech(missing: false))
        let off = CaptionListeningPlan(source: .audio, listening: .automatic, dialogue: true, follow: false)
        XCTAssertEqual(off.source, .detect)
        XCTAssertFalse(off.follow)
        XCTAssertTrue(off.requiresLocal)
    }

    func testExplicitTracksNeverBecomeARecordingScanAfterChangingStyles() {
        let chosen = CaptionAudioChoice.tracks([UUID(), UUID()])
        for source in [CaptionListeningPlan.Source.audio, .detect] {
            for choice in [chosen, .everything, .tracks([])] {
                let plan = CaptionListeningPlan(source: source, listening: choice, dialogue: true)
                XCTAssertEqual(plan.source, .audio)
                XCTAssertEqual(plan.listening, choice)
                XCTAssertTrue(plan.needsSpeech(missing: false))
                XCTAssertTrue(plan.requiresLocal)
            }
        }
        let saved = CaptionListeningPlan(source: .transcript, listening: chosen, dialogue: true)
        XCTAssertEqual(saved.source, .transcript)
        XCTAssertFalse(saved.needsSpeech(missing: true))
        XCTAssertTrue(saved.requiresLocal)
    }

    func testOtherPresetsKeepTheirPrivacyAndSourceChoices() {
        for source in [CaptionListeningPlan.Source.audio, .detect, .transcript] {
            let plan = CaptionListeningPlan(source: source, listening: .everything, dialogue: false)
            XCTAssertFalse(plan.follow)
            XCTAssertEqual(plan.source, source)
            XCTAssertEqual(plan.requiresLocal, source == .detect)
        }
    }

    func testRestyleUsesDialoguePaletteAndKeepsEditedInksAcrossStyleChanges() {
        let word = TitleWord(text: "Hello", start: .zero, duration: .init(seconds: 1), speaker: 1)
        var plain = TitleContent(text: word.text)
        plain.words = [word]
        let style = GameDialogue.preset.style
        XCTAssertEqual(CaptionRestyle.applying(style, to: [plain]), style)
        var edited = plain.withLook(of: GameDialogue.title(for: 1))
        let custom = RGBA(0.37, 0.61, 0.44)
        GameDialogue.apply(custom, to: &edited)
        let same = CaptionRestyle.applying(style, to: [edited, edited])
        XCTAssertEqual(same.speakerStyles.filter { $0.speaker == 1 }.count, 1)
        XCTAssertEqual(GameDialogue.ink(1, style: same), custom)
        XCTAssertEqual(GameDialogue.ink(0, style: same), GameDialogue.palette[0])
        let regular = CaptionRestyle.applying(CaptionStyle(), to: [edited])
        XCTAssertEqual(regular.look(for: 1).title.color, custom)
    }
}
