import EditorCore
import XCTest
@testable import Editor

final class SpeakerReadWindowTests: XCTestCase {
    private func word(_ start: Double, _ duration: Double = 0.3) -> TranscriptWord {
        TranscriptWord(text: "word", start: Time(seconds: start), duration: Time(seconds: duration))
    }

    func testReadsOnlyTheSelectedSpeech() {
        let words = [word(0), word(0.5), word(1), word(10), word(25)]
        let plan = SpeakerReadWindow.plan(words: words, indices: [1, 2, 3], length: Time(seconds: 30))
        XCTAssertEqual(plan.map(\.indices), [[1, 2], [3]])
        XCTAssertEqual(plan.map(\.range), [TimeRange(start: words[1].start, end: words[2].end), words[3].range])
    }

    func testSkipsIneligibleWordsBeforeOpeningTheReader() {
        var words = [word(0), word(1), word(2, 0.1), word(3), word(3.2), word(5), word(6)]
        words[0].speakerCleared = true
        words[1].confidence = 0.3
        words[5].confidence = 0
        let plan = SpeakerReadWindow.plan(words: words, indices: Array(words.indices), length: Time(seconds: 6))
        XCTAssertEqual(plan.map(\.indices), [[5]])
    }

    func testLimitsLongContinuousSpeechAndKeepsTheLastWord() {
        let words = (0..<50).map { word(Double($0) * 0.25, 0.25) }
        let plan = SpeakerReadWindow.plan(words: words, indices: Array(words.indices), length: Time(seconds: 12.5))
        XCTAssertEqual(plan.map(\.range.duration), [Time(seconds: 12), Time(seconds: 0.5)])
        XCTAssertEqual(plan.flatMap(\.indices), Array(words.indices))
    }

    func testDecodedSilenceAndUndecodedGapsAreDifferentEvidence() {
        var pcm = [Float](repeating: 0, count: 12)
        var decoded = IndexSet()
        for offset in [-1, 3, 8, 14] {
            decoded.insert(integersIn: SpeakerReadWindow.place([0, 0, 0, 0], at: offset, into: &pcm))
        }
        XCTAssertTrue(decoded.contains(integersIn: 0..<7))
        XCTAssertTrue(decoded.contains(integersIn: 8..<12))
        XCTAssertFalse(decoded.contains(integersIn: 6..<9))
        XCTAssertEqual(pcm, Array(repeating: 0, count: 12))
        decoded.insert(integersIn: SpeakerReadWindow.place([0], at: 7, into: &pcm))
        XCTAssertTrue(decoded.contains(integersIn: 0..<12))
    }

    func testLateBuffersAndPrerollStayAtTheirSourceTimes() {
        var pcm = [Float](repeating: 0, count: 8)
        SpeakerReadWindow.place([1, 2, 3], at: -1, into: &pcm)
        SpeakerReadWindow.place([4, 5], at: 4, into: &pcm)
        SpeakerReadWindow.place([6, 7], at: 7, into: &pcm)
        SpeakerReadWindow.place([8], at: 9, into: &pcm)
        XCTAssertEqual(pcm, [2, 3, 0, 0, 4, 5, 0, 6])
    }
}
