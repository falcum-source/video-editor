import EditorCore
import XCTest
@testable import Editor

final class SpeechBoundaryTests: XCTestCase {
    private func word(_ text: String, _ second: Double, _ duration: Double = 0.16,
                      _ confidence: Double = 0.9) -> TranscribedWord {
        TranscribedWord(text: text, start: Time(seconds: second), duration: Time(seconds: duration),
                        confidence: confidence)
    }

    private func join(_ old: [TranscribedWord], _ current: [TranscribedWord]) -> [TranscribedWord] {
        let chunks = SpeechPass.chunks(for: Time(seconds: 22))
        let local = current.map { input in
            var word = input
            word.start -= chunks[1].range.start
            return word
        }
        return SpeechPass.join([(chunks[0], old), (chunks[1], local)])
    }

    func testSwitchingScriptsKeepsOneWholeRepresentationAndTheNextWord() {
        for start in [13.1, 14.1] {
            let split = [word("你", start), word("好", start + 0.16)]
            let merged = [word("你好！", start, 0.32)]
            let tail = [word("OK", start + 0.35)]
            XCTAssertEqual(join(split, merged + tail), (start < 14 ? split : merged) + tail)
            XCTAssertEqual(join(merged, split + tail), (start < 14 ? merged : split) + tail)
        }
    }

    func testApostrophesAccentsAndRepetitionAcrossTheCut() {
        let split = [word("J’", 13.9, 0.08), word("écoute", 13.98, 0.32)]
        let merged = [word("J'écoute.", 13.9, 0.4)]
        let repeats = [word("Jo", 14.31, 0.1), word("Jo!", 14.43, 0.1)]
        XCTAssertEqual(join(split + repeats, merged + repeats), merged + repeats)
        XCTAssertEqual(join(merged, split + repeats), split + repeats)
    }

    func testRepeatedNamesSurviveAcrossRequestsEvenInsideTheDriftTolerance() {
        let first = word("李", 14.1, 0.08), next = word("李!", 14.22, 0.08)
        XCTAssertEqual(join([first], [next]), [first, next])
        XCTAssertEqual(join([first, next], [next]), [first, next])
    }

    func testStrongAlignedWordWinsAgainstVeryWeakGuessWithoutAssumingLanguage() {
        for start in [13.2, 14.2] {
            let strong = word("DÉJÀ", start, 0.3, 0.97)
            let weak = word("dear", start + 0.02, 0.29, 0.01)
            let last = word("你好", start + 0.35)
            XCTAssertEqual(join([strong], [weak, last]), [strong, last])
            XCTAssertEqual(join([weak], [strong, last]), [strong, last])
            let unknown = word("déjà", start, 0.3, 0)
            let plausible = word("dear", start, 0.3, 0.7)
            XCTAssertEqual(join([strong], [unknown]), [start < 14 ? strong : unknown])
            XCTAssertEqual(join([strong], [plausible]), [start < 14 ? strong : plausible])
        }
    }

    func testConfidenceCannotMoveAnUnalignedAccentChangeOrEatTheTail() {
        let first = word("déjà", 14.1, 0.3, 0.98)
        let revision = word("deja", 14.22, 0.3, 0.01)
        let repeated = word("déjà", 14.56, 0.12, 0)
        // Only 60 percent overlap. The scores alone cannot force the
        // original spelling or override the timing of the owning request.
        XCTAssertEqual(join([first], [revision, repeated]), [revision, repeated])
    }

    func testRecoveryAlsoStitchesSplitWordsWithoutChangingTheFinalPhrase() throws {
        let final = word("Voilà!", 13.2)
        let chunks = SpeechPass.recoveryChunks(duration: Time(seconds: 15), words: [final], onDevice: true)
        let first = try XCTUnwrap(chunks.first)
        let next = try XCTUnwrap(chunks.dropFirst().first)
        let split = [word("こ", 5.56, 0.12), word("ん", 5.68, 0.1), word("にちは", 5.78, 0.18)]
        let merged = word("こんにちは！", 5.56, 0.4)
        var local = merged
        local.start -= next.range.start
        XCTAssertEqual(SpeechPass.recovered([(first, split), (next, [local])], retaining: [final],
                                            duration: Time(seconds: 15)), [merged, final])
    }

    func testOnlyRelevantRecognitionCanResolveAGap() {
        let gap = TimeRange(start: Time(seconds: 2), end: Time(seconds: 6))
        let prior = word("fin", 1.7, 0.301)
        let later = word("begin", 5.999, 0.3)
        let weak = word("guess", 3, 0.3, 0.01)
        let unknown = word("oui", 4, 0.3, 0)
        XCTAssertEqual(SpeechPass.unresolvedGaps([gap], after: [prior, weak, later]), [gap])
        XCTAssertTrue(SpeechPass.unresolvedGaps([gap], after: [prior, weak, unknown, later]).isEmpty)
    }
}
