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
        return TranscriptSpeakerOptions(words: doc.words[...], files: files, used: doc.usedSpeakers, usedByFile: doc.usedByFile)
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

    private func batch(_ files: [Transcript]) -> TranscriptSpeakerOptions {
        let all = Dictionary(uniqueKeysWithValues: files.map { ($0.mediaID, $0) })
        let timeline = files.flatMap { file in
            Clip(mediaID: file.mediaID, start: .zero, duration: Time(seconds: 1))
                .timelineWords(file, trackID: UUID())
        }
        let doc = TranscriptDocument(timeline: timeline, source: nil, files: all, rate: .fps30)
        return TranscriptSpeakerOptions(words: doc.words[...], files: all,
                                        used: doc.usedSpeakers, usedByFile: doc.usedByFile)
    }

    func testConflictingNamesKeepLocalChoiceButBlockSharedAssignment() {
        let source = transcript([0], names: ["Alex"])
        let other = transcript([0], names: ["Sam"])
        let local = options(source, others: [other])
        XCTAssertEqual(local.shared.map(\.name), ["Alex"])
        XCTAssertTrue(local.shared[0].local)
        XCTAssertTrue(local.shared[0].newIn.isEmpty)
        let choices = batch([source, other])
        XCTAssertTrue(choices.shared.isEmpty)
        XCTAssertTrue(choices.hasConflicts)
        XCTAssertEqual(choices.next, 1)
    }

    func testImportCannotRenameAnUnselectedWordInAnOccupiedNumberedSlot() {
        let source = transcript([nil, 0], names: ["Speaker 1"])
        let other = transcript([0], names: ["Sam"])
        let local = options(source, others: [other])
        XCTAssertEqual(local.shared.map(\.name), ["Speaker 1"])
        XCTAssertTrue(local.shared[0].newIn.isEmpty)
        let choices = batch([source, other])
        XCTAssertTrue(choices.hasConflicts)
        XCTAssertTrue(choices.shared.isEmpty)
    }

    func testBatchMayCopyANameIntoAnUnusedSlotAndListsLocalVoicesFirst() {
        let a = transcript([nil], names: ["Speaker 1", "Alex"])
        let b = transcript([nil])
        let c = transcript([0], names: ["Sam"])
        let local = options(a, others: [c])
        XCTAssertEqual(local.shared.map(\.name), ["Alex", "Sam"])
        XCTAssertEqual(local.shared.map(\.local), [true, false])
        let choices = batch([a, b])
        XCTAssertEqual(choices.shared.map(\.name), ["Alex"])
        XCTAssertEqual(choices.shared.first?.newIn, [b.mediaID])
        XCTAssertFalse(choices.hasConflicts)
    }

    func testRepeatedNamesAreDistinctWithoutChangingSavedText() {
        let source = transcript([0], names: ["Alex"])
        let other = transcript([1], names: ["", "Alex"])
        let choices = options(source, others: [other])
        XCTAssertEqual(choices.shared.map { choices.title(for: $0) }, ["Alex · Speaker 1", "Alex · Speaker 2"])
        XCTAssertEqual(choices.shared.map(\.name), ["Alex", "Alex"])
    }

    func testReviewCountsRepeatedWordsOncePerSourceAndAllVisibleAppearances() {
        let a = transcript([0, 0, 1])
        let b = transcript([0])
        let files = [a.mediaID: a, b.mediaID: b]
        func occurrence(_ t: Transcript, _ start: Double, _ duration: Double) -> [TimelineWord] {
            Clip(mediaID: t.mediaID, start: Time(seconds: start), duration: Time(seconds: duration))
                .timelineWords(t, trackID: UUID())
        }
        let timeline = occurrence(a, 0, 2) + occurrence(b, 2, 1) + occurrence(a, 3, 1)
        let doc = TranscriptDocument(timeline: timeline, source: nil, files: files, rate: .fps30)
        XCTAssertEqual(doc.scope(of: 0...0), .init(recordings: 1, sourceWords: 1, timelineWords: 2))
        XCTAssertEqual(doc.scope(of: 0...3), .init(recordings: 2, sourceWords: 3, timelineWords: 4))
        let source = TranscriptDocument(timeline: timeline, source: a.mediaID, files: files, rate: .fps30)
        XCTAssertTrue(source.timeline.isEmpty)
        XCTAssertEqual(source.scope(of: 0...1), doc.renameScope(0, in: a))
        XCTAssertEqual(source.scope(of: 0...1), .init(recordings: 1, sourceWords: 2, timelineWords: 3))
        XCTAssertEqual(source.scope(of: 2...2), .init(recordings: 1, sourceWords: 1, timelineWords: 0))
    }

    func testDetectedReviewIsolatesManualWordsAndRepeatedClips() {
        let a = transcript([0, 0, 0, 0, 1])
        let b = transcript([1])
        let files = [a.mediaID: a, b.mediaID: b]
        let inferred: [UUID: Set<Int>] = [a.mediaID: [0, 2, 3, 4], b.mediaID: [0]]
        func occurrence(_ t: Transcript, _ start: Double, _ duration: Double) -> [TimelineWord] {
            Clip(mediaID: t.mediaID, start: Time(seconds: start), duration: Time(seconds: duration))
                .timelineWords(t, trackID: UUID())
        }
        let timeline = occurrence(a, 0, 5) + occurrence(b, 5, 1) + occurrence(a, 6, 1)
        let doc = TranscriptDocument(timeline: timeline, source: nil, files: files, rate: .fps30, inferred: inferred)
        XCTAssertEqual(doc.detected, [0...0, 2...3, 4...4, 5...5, 6...6])
        XCTAssertNil(doc.detection(0...2)) // Includes a manual word.
        XCTAssertNil(doc.detection(3...4)) // Two speakers.
        XCTAssertNil(doc.detection(4...5)) // Same number in different recordings.
        XCTAssertEqual(doc.detection(0...0)?.scope.timelineWords, 2)
        XCTAssertEqual(doc.detection(2...3)?.indices, [2, 3])
        XCTAssertEqual(doc.detection(3...3)?.indices, [3])
        XCTAssertEqual(doc.detection(6...6)?.indices, [0])
        XCTAssertEqual(doc.speakerPassage(from: 0...0, forward: true, filter: .detected), 2...3)
        XCTAssertEqual(doc.speakerPassage(from: 0...0, forward: false, filter: .detected), 6...6)
        let source = TranscriptDocument(timeline: timeline, source: a.mediaID, files: files, rate: .fps30,
                                        inferred: inferred)
        XCTAssertEqual(source.detected, [0...0, 2...3, 4...4])
        XCTAssertEqual(source.detection(0...0)?.scope.timelineWords, 2)
        var refreshed = doc
        refreshed.updateDetected([a.mediaID: [3, 4], b.mediaID: [0]])
        XCTAssertEqual(refreshed.id, doc.id)
        XCTAssertEqual(refreshed.detected, [3...3, 4...4, 5...5]) // Both uses of word 0 disappear.
        refreshed.updateDetected(inferred)
        XCTAssertEqual(refreshed.detected, doc.detected)
    }
}
