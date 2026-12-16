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

    func testPairOfReferenceVoicesExcludesTheReplyItsRepeatsAndOtherRecordings() throws {
        let a = file([0, 1, 0, 1]), b = file([1])
        let files = [a.mediaID: a, b.mediaID: b]
        let clips = [a, a, b].enumerated().map { index, file in
            Clip(mediaID: file.mediaID, start: Time(seconds: 4 * Double(index)), duration: Time(seconds: 4))
        }
        let track = UUID()
        let words = clips.flatMap { $0.timelineWords(files[$0.mediaID]!, trackID: track) }
        let doc = TranscriptDocument(timeline: words, source: nil, files: files, rate: .ntsc30)
        func pin(_ index: Int) throws -> SpeakerExample {
            try XCTUnwrap(SpeakerExample(index...index, in: doc, files: files, inferred: [:]))
        }
        let first = try pin(0), second = try pin(3)
        XCTAssertTrue(first.canPair(with: second, selection: 1...1, in: doc))
        XCTAssertTrue(second.canPair(with: first, selection: 5...5, in: doc))
        XCTAssertFalse(second.canPair(with: first, selection: 7...7, in: doc))
        XCTAssertFalse(first.canPair(with: first, selection: 1...1, in: doc))
        XCTAssertFalse(first.canPair(with: try pin(2), selection: 1...1, in: doc))
        XCTAssertFalse(first.canPair(with: try pin(8), selection: 1...1, in: doc))
        XCTAssertFalse(first.canPair(with: second, selection: 8...8, in: doc))
        let changed = TranscriptDocument(timeline: words, source: nil, files: files, rate: .ntsc30)
        XCTAssertFalse(first.canPair(with: second, selection: 1...1, in: changed))
        XCTAssertEqual(doc.words[1].speaker, 1)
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

    func testReferenceExplainsOnlyObservableRestrictionsAndRejectsRetimedRows() throws {
        var voice = file([0, 1, 1, nil, 0, 2])
        let id = voice.mediaID
        voice.words[1].duration = Time(seconds: 1.4)
        voice.words[5].duration = Time(seconds: 9)
        let doc = TranscriptDocument(timeline: [], source: id, files: [id: voice], rate: .fps30)
        func review(_ run: ClosedRange<Int>?, guessed: Set<Int> = []) -> Result<SpeakerExample, SpeakerExample.Restriction> {
            SpeakerExample.review(run, in: doc, files: [id: voice], inferred: [id: guessed])
        }
        XCTAssertEqual(review(nil), .failure(.selection))
        XCTAssertEqual(review(1...2), .failure(.overlap))
        XCTAssertEqual(review(2...2), .failure(.overlap))
        XCTAssertEqual(review(3...3), .failure(.unlabelled))
        XCTAssertEqual(review(4...4, guessed: [4]), .failure(.detected))
        XCTAssertEqual(review(5...5), .failure(.duration))
        let clean = try review(0...0).get()
        voice.words[0].duration = Time(seconds: 0.5)
        XCTAssertNotEqual(try review(0...0).get(), clean)
        voice.words[0].speaker = 2
        XCTAssertEqual(review(0...0), .failure(.stale))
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

    func testCompareUsesSameWordingWithinEachVoiceAndNeverRanksOnePersonAboveAnotherBySimilarity() throws {
        var voice = file([0, 1, 0, nil, 1])
        voice.words[0].text = "Ready?"
        voice.words[3].text = "ready"
        let id = voice.mediaID
        var root = Project(name: "Meeting")
        root.media = [MediaItem(id: id, name: "A", kind: .audio, fileName: "a.m4a", duration: Time(seconds: 5), hasAudio: true)]
        func choices(_ pending: Set<Int>) -> [SpeakerExample] {
            let files = [id: voice]
            let doc = TranscriptDocument(timeline: [], source: id, files: files, rate: .ntsc30, inferred: [id: pending])
            return SpeakerExample.choices(for: 3...3, in: doc, files: files, inferred: [id: pending], root: root)
        }
        XCTAssertEqual(choices([]).map(\.voice.speaker), [0, 1])
        XCTAssertEqual(choices([]).map(\.run), [0...0, 4...4])
        XCTAssertEqual(choices([0]).map(\.run), [2...2, 4...4])
        voice.words[0].text = "Wait"
        XCTAssertEqual(choices([]).map(\.run), [2...2, 4...4])
        XCTAssertTrue(choices([0, 1, 2, 4]).isEmpty)
    }

    func testShortOverlapsCanCompareCleanCorrectedSubrangesWithoutIncludingGuesses() {
        var voice = file([0, 0, 0, 1, nil, 1])
        let id = voice.mediaID
        var root = Project(name: "Overlapping speech")
        root.media = [MediaItem(id: id, name: "A", kind: .audio, fileName: "a.m4a", duration: Time(seconds: 6), hasAudio: true)]
        voice.words[3].duration = Time(seconds: 1.1)
        voice.words[4].duration = Time(seconds: 0.1)
        let files = [id: voice]
        let doc = TranscriptDocument(timeline: [], source: id, files: files, rate: .ntsc30)
        XCTAssertTrue(doc.includesOverlap(4...4))
        let choices = SpeakerExample.choices(for: 4...4, in: doc, files: files, inferred: [id: [0, 2]], root: root)
        XCTAssertEqual(choices.map(\.run), [1...1, 5...5])
        XCTAssertTrue(SpeakerExample.choices(for: 4...4, in: doc, files: files,
                                              inferred: [id: [0, 1, 2, 5]], root: root).isEmpty)
    }

    func testRepeatedSourceWordAndOtherRecordingNeverBecomeExamples() throws {
        let a = file([0, 1]), b = file([0, 1, 2])
        let files = [a.mediaID: a, b.mediaID: b]
        var root = Project(name: "Two edits")
        root.media = [a, b].map {
            MediaItem(id: $0.mediaID, name: "Audio", kind: .audio, fileName: "\($0.mediaID).wav",
                      duration: Time(seconds: 3), hasAudio: true)
        }
        let track = root.audioTracks[0].id
        for (i, item) in [a, b, a].enumerated() {
            _ = try root.insert(media: item.mediaID, inTrack: track, at: Time(seconds: Double(i) * 3))
        }
        let doc = TranscriptDocument(timeline: root.timelineWords(files), source: nil, files: files, rate: .ntsc30)
        let choices = SpeakerExample.choices(for: 0...0, in: doc, files: files, inferred: [:], root: root)
        XCTAssertEqual(choices.map(\.voice.speaker), [1])
        XCTAssertEqual(choices.map(\.run), [1...1])
        XCTAssertTrue(SpeakerExample.choices(for: 1...2, in: doc, files: files, inferred: [:], root: root).isEmpty)
    }

    func testCensoredMatchNeverDisplacesAnAudibleAlternative() throws {
        var voice = file([0, 1, 0, nil])
        voice.words[0].text = "secret"
        voice.words[3].text = "Secret?"
        let id = voice.mediaID
        var root = Project(name: "Protected example")
        root.media = [MediaItem(id: id, name: "A", kind: .audio, fileName: "a.m4a", duration: Time(seconds: 4), hasAudio: true)]
        let clip = try root.insert(media: id, inTrack: root.audioTracks[0].id, at: .zero)
        let files = [id: voice]
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let hit = try XCTUnwrap(root.censorHits(files, cleanup: cleanup).first)
        try root.autoCensor(files, choices: [hit.id: .mute], cleanup: cleanup, pitch: 880, level: 0.4)
        _ = try root.nest(clipIDs: [clip.id])
        let doc = TranscriptDocument(timeline: [], source: id, files: files, rate: .ntsc30)
        let choices = SpeakerExample.choices(for: 3...3, in: doc, files: files, inferred: [:], root: root)
        XCTAssertEqual(choices.map(\.run), [2...2, 1...1])
    }
}
