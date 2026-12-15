import EditorCore
import XCTest
@testable import Editor

final class TranscriptSpeakerOptionsTests: XCTestCase {
    private func transcript(_ assignments: [Int?], names: [String] = []) -> Transcript {
        let words = assignments.enumerated().map { index, speaker in
            TranscriptWord(text: "word", start: Time(seconds: Double(index)), duration: Time(seconds: 0.5), speaker: speaker)
        }
        return Transcript(mediaID: UUID(), locale: "en", words: words, speakers: names)
    }

    private func options(_ selected: Transcript, others: [Transcript] = []) -> TranscriptSpeakerOptions {
        let files = Dictionary(uniqueKeysWithValues: ([selected] + others).map { ($0.mediaID, $0) })
        let doc = TranscriptDocument(timeline: [], source: selected.mediaID, files: files, rate: .fps30)
        return TranscriptSpeakerOptions(words: doc.words[...], files: files, used: doc.usedSpeakers)
    }

    func testNumberedSpeakersIncludeOtherSourcesButNotPadding() {
        let selected = transcript([nil], names: ["Speaker 1", " ", "Speaker 3"])
        let other = transcript([2, 2, 63], names: ["", "", " Speaker 3 "])
        let choices = options(selected, others: [other])
        XCTAssertEqual(choices.shared.map(\.index), [2, 63])
        XCTAssertEqual(choices.shared.map(\.name), ["Speaker 3", "Speaker 64"])
        XCTAssertTrue(choices.shared.allSatisfy { $0.newIn.isEmpty })
        XCTAssertNil(choices.next)
    }

    func testBlankLabelUsesNumberInHeadingAndMenu() {
        let source = transcript([1], names: ["Speaker 1", " \n "])
        let doc = TranscriptDocument(timeline: [], source: source.mediaID, files: [source.mediaID: source], rate: .fps30)
        XCTAssertTrue(doc.text.contains("Speaker 2"))
        let choices = options(source)
        XCTAssertEqual(choices.shared.map(\.name), ["Speaker 2"])
        XCTAssertTrue(choices.canClear)
        XCTAssertTrue(choices.canRename)
    }

    func testNewSpeakerAppendsAfterBothPaddingAndUnnamedAssignments() {
        XCTAssertEqual(options(transcript([0], names: ["", "", "Speaker 3"])).next, 3)
        let choices = options(transcript([4, -1, 64, Int.max]))
        XCTAssertEqual(choices.shared.map(\.index), [4])
        XCTAssertEqual(choices.next, 5)
    }

    func testRealNamesAreTrimmedAndOnlyAppliedToMissingSources() {
        let named = transcript([nil], names: [" Alex \n"])
        let same = transcript([0], names: ["Alex"])
        let missing = transcript([nil], names: ["Speaker 1"])
        let known = options(named, others: [same, missing])
        XCTAssertEqual(known.shared.map(\.name), ["Alex"])
        XCTAssertEqual(known.shared.first?.newIn, [])
        let recipient = options(missing, others: [named, same])
        XCTAssertEqual(recipient.shared.first?.newIn, [missing.mediaID])
    }

    func testConflictingRealNamesCannotFallBackToNumber() {
        let source = transcript([0], names: ["Alex"])
        let other = transcript([0], names: ["Sam"])
        let choices = options(source, others: [other])
        XCTAssertTrue(choices.shared.isEmpty)
        XCTAssertEqual(choices.next, 1)
    }
}
