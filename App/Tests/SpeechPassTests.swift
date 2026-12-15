import EditorCore
import XCTest
@testable import Editor

final class SpeechPassTests: XCTestCase {
    private func word(_ text: String, _ seconds: Double) -> TranscribedWord {
        TranscribedWord(text: text, start: Time(seconds: seconds), duration: Time(seconds: 0.3))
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
        XCTAssertEqual(SpeechPass.recovered(answers, before: last, duration: duration),
                       [word("Start.", 0.3), word("Here.", 5.2), word("Middle.", 11)] + last)
        XCTAssertEqual(SpeechPass.recovered([], before: last, duration: duration), last)
    }

    func testEmptyRecoveryAndNoRedundantRetry() {
        XCTAssertEqual(SpeechPass.recoveryChunks(duration: Time(seconds: 15), words: []).count, 3)
        XCTAssertTrue(SpeechPass.recoveryChunks(duration: Time(seconds: 15), words: [word("Hi.", 0.2)]).isEmpty)
        XCTAssertTrue(SpeechPass.recoveryChunks(duration: Time(seconds: 5), words: []).isEmpty)
    }

    func testGapBeyondOverlapKeepsItsOwnTime() {
        let samples = (0..<96000).map { i -> Float in
            guard i >= 48000 else { return 0 }
            let level: Double = i % 4000 < 2000 ? 0.12 : 0.01
            return Float(level * sin(Double(i) * 0.4))
        }
        let gaps = SpeechPass.possibleGaps(samples, sampleRate: 16000, offset: Time(seconds: 13))
        XCTAssertEqual(gaps, [TimeRange(start: Time(seconds: 16), duration: Time(seconds: 3))])
    }

    func testRecoveryBoundaryRetainsDistinctWordsAndDropsSameTokenJitter() {
        let duration = Time(seconds: 15)
        let next = [word("One", 5)]
        let chunk = SpeechPass.recoveryChunks(duration: duration, words: next)[0]
        var echo = word("One.", 4.9)
        echo.duration = Time(seconds: 0.09)
        XCTAssertEqual(SpeechPass.recovered([(chunk, [echo])], before: next, duration: duration), next)
        let joined = SpeechPass.recovered([(chunk, [word("Here", 4.71)])], before: next, duration: duration)
        XCTAssertEqual(joined.map(\.text), ["Here", "One"])
        XCTAssertEqual(joined.first?.end, next[0].start)
    }
}
