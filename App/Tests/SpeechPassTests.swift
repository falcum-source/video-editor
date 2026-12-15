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
        let result = Project.mergeTranscriptions(chunks.map { chunk in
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
}
