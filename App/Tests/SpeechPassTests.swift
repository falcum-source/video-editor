import EditorCore
import XCTest
@testable import Editor

final class SpeechPassTests: XCTestCase {
    private func word(_ text: String, _ seconds: Double) -> TranscribedWord {
        TranscribedWord(text: text, start: Time(seconds: seconds), duration: Time(seconds: 0.3))
    }

    func testGapReviewConsolidatesOverlappingRequestsAndClampsToEdit() {
        func gap(_ start: Double, _ end: Double) -> TimeRange {
            TimeRange(start: Time(seconds: start), end: Time(seconds: end))
        }
        let reported = [gap(14, 20), gap(10, 15), gap(12, 14), gap(20, 21), gap(-1, 1), gap(7, 7), gap(55, 58)]
        XCTAssertEqual(SpeechPass.reviewGaps(reported, duration: Time(seconds: 56)), [gap(0, 1), gap(10, 21), gap(55, 56)])
    }

    func testAutomaticFullMixKeepsUnresolvedMicWindowsWhenOnlyTheLastWordReturns() {
        func gap(_ start: Double, _ end: Double) -> TimeRange {
            TimeRange(start: Time(seconds: start), end: Time(seconds: end))
        }
        let duration = Time(seconds: 56)
        let mic = [gap(0, 3), gap(3, 6), gap(50, 53), gap(53, 56)]
        let initial = SpeechPass.listeningGaps(mic, earlier: [], words: [])
        func review(_ words: [TranscribedWord], mix: [TimeRange] = []) -> [TimeRange] {
            let gaps = SpeechPass.listeningGaps(mix, earlier: initial, words: words)
            return SpeechPass.reviewGaps(gaps, duration: duration)
        }
        XCTAssertEqual(review([]), [gap(0, 6), gap(50, 56)])
        let closing = word("Closing", 55.7)
        XCTAssertEqual(review([closing]), [gap(0, 6), gap(50, 53)])
        XCTAssertEqual(review([closing], mix: [gap(2, 7), gap(20, 21)]), [gap(0, 7), gap(20, 21), gap(50, 53)])
        XCTAssertTrue(review([word("First", 1), word("next", 4), word("last", 51), closing]).isEmpty)
    }

    func testKeepsUtterancesAcrossPausesAndReplacesRevisions() {
        var pass = SpeechPass()
        pass.receive([word("Hello", 0.2), word("word", 0.6)])
        pass.receive([word("Hello", 0.25), word("world.", 0.65)])
        pass.receive([word("Go", 5)])
        pass.receive([word("Go!", 5.1)])
        pass.receive([word("One", 12), word("more.", 12.5)])
        XCTAssertEqual(pass.words.map(\.text), ["Hello", "world.", "Go!", "One", "more."])
        XCTAssertEqual(pass.words.first?.start, Time(seconds: 0.25))
    }

    func testShortDisjointWordSurvivesAReset() {
        var pass = SpeechPass()
        pass.receive([TranscribedWord(text: "I", start: .zero, duration: Time(seconds: 0.1))])
        pass.receive([word("go", 0.2)])
        XCTAssertEqual(pass.words.map(\.text), ["I", "go"])
    }

    func testOverlapKeepsOneWordDespiteTimestampDriftAndMissingResults() {
        let chunks = SpeechPass.chunks(for: Time(seconds: 22))
        let early = word("Today", 13.8)
        let late = word("Today.", 13.9)
        for (lhs, rhs) in [([early], [late]), ([late], [early]), ([], [early]), ([late], [])] {
            let second = rhs.map { word($0.text, $0.start.seconds - chunks[1].range.start.seconds) }
            let joined = SpeechPass.join([(chunks[0], lhs), (chunks[1], second)])
            XCTAssertEqual(joined.count, 1)
            XCTAssertTrue(joined.first?.text.hasPrefix("Today") == true)
        }
    }

    func testCumulativeResultSupersedesEarlierHypotheses() {
        var pass = SpeechPass()
        pass.receive([word("A", 0)])
        pass.receive([word("B", 3)])
        let final = [word("Hey", 0.1), word("B.", 3.2)]
        pass.receive(final)
        XCTAssertEqual(pass.words, final)
    }

    func testCaptionsThroughoutFiftySixSecondRecording() {
        let duration = Time(seconds: 56.67)
        let chunks = SpeechPass.chunks(for: duration)
        XCTAssertTrue(chunks.allSatisfy { $0.range.duration <= Time(seconds: 15) })
        let source = [word("Start.", 0.2), word("Again.", 13.9), word("Middle.", 27.1),
                      word("Here.", 40), word("One", 55.8), word("more.", 56.2)]
        let result = SpeechPass.join(chunks.map { chunk in
            var pass = SpeechPass()
            for var spoken in source where chunk.range.contains(spoken.start) {
                spoken.start -= chunk.range.start
                pass.receive([spoken])
            }
            return (chunk: chunk, words: pass.words)
        })
        XCTAssertEqual(result, source)
        let lines = Project.timedCaptionLines(result, frameRate: .fps60)
        XCTAssertEqual(lines.first?.text, "Start.")
        XCTAssertEqual(lines.last?.text, "One more.")
        XCTAssertGreaterThan(lines.count, 3)
    }

    func testRecoveryFitsShortRequestsBeforeTheFinalPhrase() {
        let duration = Time(seconds: 15)
        let last = [word("One", 13.9), word("more.", 14.3)]
        let attempts = SpeechPass.recoveryChunks(duration: duration, words: last)
        XCTAssertEqual(attempts.count, 3)
        XCTAssertEqual(attempts.last?.range.end, last[0].start)
        let answers = [(attempts[0], [word("Start.", 0.3), word("Here.", 5.2)]),
                       (attempts[1], [word("Here.", 0.2)]),
                       (attempts[2], [word("Middle.", 1), word("One", 3.8)])]
        XCTAssertEqual(SpeechPass.recovered(answers, retaining: last, duration: duration),
                       [word("Start.", 0.3), word("Here.", 5.2), word("Middle.", 11)] + last)
        XCTAssertEqual(SpeechPass.recovered([], retaining: last, duration: duration), last)
    }

    func testEmptyRecoveryAndNoRedundantRetry() {
        XCTAssertEqual(SpeechPass.recoveryChunks(duration: Time(seconds: 15), words: []).count, 3)
        XCTAssertTrue(SpeechPass.recoveryChunks(duration: Time(seconds: 7), words: [word("Hi.", 3)]).isEmpty)
        XCTAssertTrue(SpeechPass.recoveryChunks(duration: Time(seconds: 5), words: []).isEmpty)
    }

    func testOverlapWordDoesNotSuppressMissingMiddleAndTail() {
        let duration = Time(seconds: 15)
        let heard = [word("Start", 0.2), word("Again", 8)]
        let attempts = SpeechPass.recoveryChunks(duration: duration, words: heard)
        XCTAssertEqual(attempts.map { $0.range.start }, [0.5, 5.5, 8.3, 13.3].map { Time(seconds: $0) })
        XCTAssertEqual(attempts[1].range.end, heard[1].start)
        XCTAssertEqual(attempts.last?.range.end, duration)
        let retries = [(attempts[0], [word("Here", 5.2)]),
                       (attempts[1], [word("Here.", 0.2), word("Again", 2.4)]),
                       (attempts[2], [word("End", 4)])]
        let recovered = SpeechPass.recovered(retries, retaining: heard, duration: duration)
        XCTAssertEqual(recovered, [heard[0], word("Here", 5.7), heard[1], word("End", 12.3)])
        XCTAssertEqual(SpeechPass.recovered([retries[2]], retaining: heard, duration: duration),
                       heard + [word("End", 12.3)])
    }

    func testShortFinalChunkCanRetryASmallerGap() {
        let duration = Time(seconds: 5)
        let attempts = SpeechPass.recoveryChunks(duration: duration, words: [word("Hi", 0.2)])
        XCTAssertEqual(attempts.map(\.range), [TimeRange(start: Time(seconds: 0.5), end: duration)])
    }

    func testUnresolvedGapsIncludeLaterLossesAfterARecoveredPassage() {
        let gaps = [1, 3, 5].map { TimeRange(start: Time(seconds: Double($0)), duration: Time(seconds: 2)) }
        let words = [word("Here", 0.7), word("Again", 3), word("End", 7)]
        XCTAssertEqual(SpeechPass.unresolvedGaps([gaps[2], gaps[0], gaps[1]], after: words), [gaps[0], gaps[2]])
    }

    func testGapBeyondOverlapKeepsItsOwnTime() {
        let samples = (0..<96000).map { i -> Float in
            guard i >= 48000 else { return 0 }
            let level: Double = i % 4000 < 2000 ? 0.12 : 0.01
            return Float(level * sin(Double(i) * 0.4))
        }
        let window = TimeRange(start: Time(seconds: 13), duration: Time(seconds: 6))
        let gaps = SpeechPass.possibleGaps(samples, sampleRate: 16000, window: window)
        XCTAssertEqual(gaps, [TimeRange(start: Time(seconds: 16), duration: Time(seconds: 3))])
    }

    func testRecoveryBoundaryRetainsDistinctWordsAndDropsSameTokenJitter() {
        let duration = Time(seconds: 15)
        let next = [word("One", 5)]
        let chunk = SpeechPass.recoveryChunks(duration: duration, words: next)[0]
        var echo = word("One.", 4.9)
        echo.duration = Time(seconds: 0.09)
        XCTAssertEqual(SpeechPass.recovered([(chunk, [echo])], retaining: next, duration: duration), next)
        let joined = SpeechPass.recovered([(chunk, [word("Here", 4.71)])], retaining: next, duration: duration)
        XCTAssertEqual(joined.map(\.text), ["Here", "One"])
        XCTAssertEqual(joined.first?.end, next[0].start)
    }
}
