import EditorCore
import XCTest
@testable import Editor

final class SpeakerExampleTests: XCTestCase {
    private func file(_ speakers: [Int?]) -> Transcript {
        let words = speakers.enumerated().map { i, speaker in
            TranscriptWord(text: "Tone \(i)", start: Time(seconds: Double(i)), duration: Time(seconds: 0.6), speaker: speaker)
        }
        return Transcript(mediaID: UUID(), locale: "en", words: words)
    }

    func testExampleRequiresOneShortLabelledPassage() throws {
        var voice = file([0, 0, nil, 1, 1, 63, 64])
        voice.words[3].duration = Time(seconds: 1.1)
        voice.words[6].duration = Time(seconds: 9)
        let files = [voice.mediaID: voice]
        let doc = TranscriptDocument(timeline: [], source: voice.mediaID, files: files, rate: .ntsc30)
        func pin(_ run: ClosedRange<Int>?) -> SpeakerExample? {
            SpeakerExample(run, in: doc, files: files, inferred: [:])
        }
        XCTAssertEqual(pin(0...1)?.run, 0...1)
        XCTAssertEqual(pin(5...5)?.voice.speaker, 63)
        for run in [nil, -1...0, 0...2, 1...3, 2...2, 3...3, 4...4, 6...6, 6...7] {
            XCTAssertNil(pin(run))
        }
        voice.words[6].speaker = 0
        let long = [voice.mediaID: voice]
        let current = TranscriptDocument(timeline: [], source: voice.mediaID, files: long, rate: .ntsc30)
        XCTAssertNil(SpeakerExample(6...6, in: current, files: long, inferred: [:]))
    }

    func testConfirmationUndoAndLaterEditsInvalidateExample() {
        var voice = file([1, 1, 1])
        let id = voice.mediaID
        let doc = TranscriptDocument(timeline: [], source: id, files: [id: voice], rate: .ntsc30)
        func pin(_ inferred: Set<Int>) -> SpeakerExample? {
            SpeakerExample(0...1, in: doc, files: [id: voice], inferred: [id: inferred])
        }
        XCTAssertNil(pin([1]))
        XCTAssertNotNil(pin([]))
        XCTAssertNil(pin([0]))
        voice.words[0].text = "Changed"
        XCTAssertNil(pin([]))
        voice.words[0].text = doc.words[0].text
        voice.words[0].speaker = 2
        XCTAssertNil(pin([]))
    }

    func testComparingNeverChangesTargetOrFollowsAnotherRecordingWithSameID() throws {
        let a = file([0, nil]), b = file([0, 0])
        let files = [a.mediaID: a, b.mediaID: b]
        let clips = [a, a, b].enumerated().map { index, file in
            Clip(mediaID: file.mediaID, start: Time(seconds: 2 * Double(index)), duration: Time(seconds: 2))
        }
        let track = UUID()
        let words = clips.flatMap { $0.timelineWords(files[$0.mediaID]!, trackID: track) }
        let doc = TranscriptDocument(timeline: words, source: nil, files: files, rate: .ntsc30)
        let example = try XCTUnwrap(SpeakerExample(0...0, in: doc, files: files, inferred: [:]))
        let target = try XCTUnwrap(doc.speakerPassage(from: example.run, forward: true, filter: .unlabelled))
        XCTAssertEqual(target, 1...1)
        XCTAssertTrue(example.canCompare(target, in: doc))
        XCTAssertTrue(example.canCompare(3...3, in: doc))
        XCTAssertEqual(example.run, 0...0)
        XCTAssertFalse(example.canCompare(3...4, in: doc))
        XCTAssertFalse(example.canCompare(4...4, in: doc))
        let reopened = TranscriptDocument(timeline: words, source: nil, files: files, rate: .ntsc30)
        XCTAssertFalse(example.canCompare(target, in: reopened))
    }
}
