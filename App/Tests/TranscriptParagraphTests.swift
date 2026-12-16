import EditorCore
import XCTest
@testable import Editor

final class TranscriptParagraphTests: XCTestCase {
    private func document(_ labels: [Int?]) -> TranscriptDocument {
        let id = UUID()
        let words = labels.enumerated().map { index, label in
            TranscriptWord(text: "café🎙️", start: Time(seconds: Double(index)), duration: Time(seconds: 1), speaker: label)
        }
        let file = Transcript(mediaID: id, locale: "en-US", words: words, speakers: ["Ana", "Bo"])
        return TranscriptDocument(timeline: [], source: id, files: [id: file], rate: .ntsc30)
    }

    func testVoiceOverSelectionDescribesOnlySingleSpeakerPassages() {
        let doc = document([1, 1, 1, 1, 0])
        let id = doc.words[0].mediaID
        let file = Transcript(mediaID: id, locale: "en-US", words: [], speakers: ["Ana", "Bo"])
        let summary = doc.reviewSummary(0...3, files: [id: file], rate: .ntsc30)
        XCTAssertEqual(summary, "Bo, \(FrameRate.ntsc30.timecode(.zero)), 4 words, café🎙️ café🎙️ café🎙️")
        XCTAssertFalse(doc.reviewSummary(0...4, files: [id: file], rate: .ntsc30).contains("Bo"))
        XCTAssertEqual(doc.reviewSummary(0...5, files: [:], rate: .ntsc30), "No passage selected")
        XCTAssertNil(doc.selection(NSRange(location: Int.max - 2, length: 3)))
        XCTAssertEqual(doc.selection(NSRange(location: 0, length: doc.text.utf16.count)), 0...4)
    }

    func testTimecodeNameAndSingleWordTaps() {
        let doc = document([0, 0, 1, 1, nil])
        XCTAssertEqual(doc.tapSelection(at: 0), 0...1)
        XCTAssertEqual(doc.tapSelection(at: (doc.text as NSString).range(of: "Bo").location), 2...3)
        XCTAssertEqual(doc.tapSelection(at: doc.ranges[3].location + 4), 3...3)
        XCTAssertEqual(doc.tapSelection(at: doc.headers[2].location + 2), 4...4)
        XCTAssertNil(doc.tapSelection(at: NSMaxRange(doc.ranges[0])))
        XCTAssertNil(doc.tapSelection(at: doc.headers[1].location))
        XCTAssertNil(doc.tapSelection(at: NSNotFound))
        XCTAssertNil(document([]).tapSelection(at: 0))
    }

    func testUnlabelledNavigationSkipsKnownVoicesAndWrapsFromPartialSelections() {
        let doc = document([0, nil, nil, 1, nil, nil, 0])
        XCTAssertEqual(doc.unlabelled, [1...2, 4...5])
        XCTAssertEqual(doc.speakerPassage(from: nil, forward: true, filter: .unlabelled), 1...2)
        XCTAssertEqual(doc.speakerPassage(from: 1...1, forward: true, filter: .unlabelled), 4...5)
        XCTAssertEqual(doc.speakerPassage(from: 4...5, forward: true, filter: .unlabelled), 1...2)
        XCTAssertEqual(doc.speakerPassage(from: 2...2, forward: false, filter: .unlabelled), 4...5)
        XCTAssertEqual(doc.speakerPassage(from: 4...5, forward: false, filter: .all), 3...3)
        XCTAssertNil(document([0]).speakerPassage(from: nil, forward: true, filter: .unlabelled))
        XCTAssertNil(document([]).speakerPassage(from: nil, forward: true, filter: .all))
    }

    func testExpandingNeverShrinksASelectionOrCrossesAHeading() {
        let doc = document(Array(repeating: 0, count: 48) + [1])
        XCTAssertEqual(doc.paragraph(containing: 23...32), 0...44)
        XCTAssertEqual(doc.paragraph(containing: 46...46), 45...47)
        XCTAssertNil(doc.paragraph(containing: 44...45))
        XCTAssertNil(doc.paragraph(containing: 46...48))
        XCTAssertNil(doc.paragraph(containing: 49...49))
    }

    func testReviewSeparatesDeliberateClearsFromUnresolvedSpeech() {
        let id = UUID()
        var words = (0..<5).map {
            TranscriptWord(text: "Yes", start: Time(seconds: Double($0)), duration: Time(seconds: 1))
        }
        words[1].speakerCleared = true
        words[2].speakerCleared = true
        let file = Transcript(mediaID: id, locale: "en", words: words)
        let clip = Clip(mediaID: id, start: .zero, duration: Time(seconds: 5))
        let timeline = clip.timelineWords(file, trackID: UUID())
        for source in [id, nil] {
            let doc = TranscriptDocument(timeline: timeline, source: source, files: [id: file], rate: .fps30)
            XCTAssertTrue(doc.separatesCleared)
            XCTAssertEqual(doc.unlabelled, [0...0, 1...2, 3...4])
            XCTAssertEqual(doc.runs(.unresolved), [0...0, 3...4])
            XCTAssertEqual(doc.speakerPassage(from: 0...0, forward: true, filter: .unresolved), 3...4)
            XCTAssertEqual(doc.speakerPassage(from: 3...4, forward: false, filter: .unresolved), 0...0)
            XCTAssertEqual(doc.tapSelection(at: (doc.text as NSString).range(of: "Speaker cleared").location), 1...2)
            XCTAssertNil(doc.paragraph(containing: 2...3))
        }
    }

    func testAutomaticReviewStopsForGapsOverlapsAndMissingSourceWords() {
        let id = UUID()
        let words = [0.0, 1, 5, 6, 6.5, 8, 9, 10].map {
            TranscriptWord(text: "Here", start: Time(seconds: $0), duration: Time(seconds: 1), speaker: 0)
        }
        let file = Transcript(mediaID: id, locale: "en", words: words)
        let clip = Clip(mediaID: id, start: .zero, duration: Time(seconds: 11))
        var timeline = clip.timelineWords(file, trackID: UUID())
        let doc = TranscriptDocument(timeline: timeline, source: nil, files: [id: file], rate: .fps30,
                                     inferred: [id: Set(words.indices)])
        XCTAssertEqual(doc.runs(.all), [0...1, 2...2, 3...3, 4...4, 5...7])
        XCTAssertEqual(doc.detected, doc.runs(.all))
        XCTAssertNil(doc.detection(1...2))
        XCTAssertNil(doc.detection(2...3))
        XCTAssertNil(doc.detection(3...4))
        timeline.remove(at: 6)
        let edited = TranscriptDocument(timeline: timeline, source: nil, files: [id: file], rate: .fps30)
        XCTAssertEqual(edited.runs(.all).suffix(2), [5...5, 6...6])
    }

    func testLongOverlapIsolatesEveryCoveredWordEvenAcrossCutsAndReverse() {
        let id = UUID()
        let words = (0..<8).map { i in
            TranscriptWord(text: "Word", start: Time(seconds: Double(i)),
                           duration: Time(seconds: i == 0 ? 6 : 0.5), speaker: 1)
        }
        let file = Transcript(mediaID: id, locale: "en", words: words)
        var clip = Clip(mediaID: id, start: .zero, duration: Time(seconds: 8))
        let all = clip.timelineWords(file, trackID: UUID())
        for source in [id, nil] {
            let doc = TranscriptDocument(timeline: all, source: source, files: [id: file], rate: .fps30,
                                         inferred: [id: Set(words.indices)])
            XCTAssertEqual(doc.detected, [0...0, 1...1, 2...2, 3...3, 4...4, 5...5, 6...7])
            XCTAssertNil(doc.detection(2...5))
            XCTAssertNotNil(doc.detection(6...7), "An exact end boundary is safe")
        }
        for reversed in [false, true] {
            clip.reversed = reversed
            let sparse = clip.timelineWords(file, trackID: UUID()).filter { $0.index >= 2 }
            let doc = TranscriptDocument(timeline: sparse, source: nil, files: [id: file], rate: .fps30,
                                         inferred: [id: Set(words.indices)])
            let sourceIndices = doc.detected.map { doc.words[$0].map(\.index) }
            XCTAssertEqual(sourceIndices, reversed ? [[7, 6], [5], [4], [3], [2]] : [[2], [3], [4], [5], [6, 7]])
        }
    }

    func testOverlapReviewIncludesBothSidesAndKeepsSourceFlagsAfterACut() {
        let id = UUID()
        let timing = [(0, 1), (1, 6), (2, 2), (3, 1), (5, 1), (7, 1), (8, 1)]
        let words = timing.map { start, length in
            TranscriptWord(text: "Take", start: Time(seconds: Double(start)), duration: Time(seconds: Double(length)), speaker: 0)
        }
        let file = Transcript(mediaID: id, locale: "en", words: words)
        let source = TranscriptDocument(timeline: [], source: id, files: [id: file], rate: .fps30)
        XCTAssertEqual(source.runs(.overlap), [1...1, 2...2, 3...3, 4...4])
        XCTAssertFalse(source.includesOverlap(0...0))
        XCTAssertTrue(source.includesOverlap(0...5))
        XCTAssertFalse(source.includesOverlap(5...6))
        XCTAssertTrue(source.reviewSummary(2...2, files: [id: file], rate: .fps30).contains("overlapping times"))
        var clip = Clip(mediaID: id, start: .zero, duration: Time(seconds: 9))
        clip.reversed = true
        let trimmed = clip.timelineWords(file, trackID: UUID()).filter { $0.index >= 4 }
        let doc = TranscriptDocument(timeline: trimmed, source: nil, files: [id: file], rate: .fps30)
        XCTAssertEqual(doc.runs(.overlap), [2...2])
        XCTAssertEqual(doc.words[2].index, 4)
        XCTAssertEqual(doc.runs(.all), [0...1, 2...2])
        XCTAssertEqual(doc.speakerPassage(from: 2...2, forward: true, filter: .overlap), 2...2)
    }

    func testTimelineOverlapAndVoiceReviewNeverPoolMatchingNamesAcrossRecordings() {
        let a = UUID(), b = UUID()
        let voiceA = TranscriptDocument.Voice(mediaID: a, speaker: 0)
        let voiceB = TranscriptDocument.Voice(mediaID: b, speaker: 0)
        let word = TranscriptWord(text: "Take", start: .zero, duration: Time(seconds: 1), speaker: 0)
        let files = [a: Transcript(mediaID: a, locale: "en", words: [word], speakers: ["Lee"]),
                     b: Transcript(mediaID: b, locale: "en", words: [word], speakers: ["Lee"])]
        func use(_ id: UUID, _ start: Double) -> [TimelineWord] {
            Clip(mediaID: id, start: Time(seconds: start), duration: Time(seconds: 1))
                .timelineWords(files[id]!, trackID: UUID())
        }
        let timeline = use(a, 0) + use(b, 0.5) + use(a, 2) + use(b, 3)
        let doc = TranscriptDocument(timeline: timeline, source: nil, files: files, rate: .fps30)
        XCTAssertEqual(doc.runs(.overlap), [0...0, 1...1])
        XCTAssertEqual(doc.runs(.voice(voiceA)), [0...0, 2...2])
        XCTAssertEqual(doc.runs(.voice(voiceB)), [1...1, 3...3])
        XCTAssertEqual(doc.position(of: 2...2, in: .voice(voiceA)), 2)
        XCTAssertNil(doc.position(of: 1...2, in: .voice(voiceA)))
        XCTAssertNil(doc.position(of: 1...1, in: .voice(voiceA)))
        XCTAssertEqual(doc.speakerPassage(from: 2...2, forward: true, filter: .voice(voiceA)), 0...0)
        XCTAssertTrue(doc.filterOptions(active: .all).contains(.voice(voiceB)))
        XCTAssertEqual(doc.scope(of: 0...0), .init(recordings: 1, sourceWords: 1, timelineWords: 2))
        let source = TranscriptDocument(timeline: timeline, source: a, files: files, rate: .fps30)
        XCTAssertTrue(source.overlaps.isEmpty)
        XCTAssertFalse(source.filterOptions(active: .all).contains(.voice(voiceA)))
        XCTAssertTrue(source.filterOptions(active: .voice(voiceA)).contains(.voice(voiceA)))
        XCTAssertFalse(source.filterOptions(active: .voice(voiceB)).contains(.voice(voiceB)))
        XCTAssertTrue(source.runs(.voice(voiceB)).isEmpty)
    }

    func testReviewLimitUsesOriginalRecordingEvenInReverse() {
        let id = UUID()
        let words = (0..<10).map {
            TranscriptWord(text: "Hello", start: Time(seconds: Double($0)), duration: Time(seconds: 1))
        }
        let file = Transcript(mediaID: id, locale: "en", words: words)
        var clip = Clip(mediaID: id, start: .zero, duration: Time(seconds: 10))
        clip.reversed = true
        let timeline = clip.timelineWords(file, trackID: UUID())
        XCTAssertEqual(timeline.first?.index, 9)
        let doc = TranscriptDocument(timeline: timeline, source: nil, files: [id: file], rate: .fps30)
        XCTAssertEqual(doc.unlabelled, [0...7, 8...9])
        XCTAssertEqual(doc.paragraph(containing: 0...7), 0...9)
        XCTAssertFalse(doc.separatesCleared)
    }

    func testHighlightFollowsOverlappingSpeechAndLeavesPausesEmpty() {
        let id = UUID()
        let text = ["你好", "👩🏽‍💻", "مَرْحَبًا", "שָׁלוֹם", "cafe\u{301}"]
        let timing = [(1, 6), (2, 1), (2, 3), (4, 0), (8, 1)]
        let words = zip(text, timing).map { value, span in
            TranscriptWord(text: value, start: Time(seconds: Double(span.0)), duration: Time(seconds: Double(span.1)))
        }
        let file = Transcript(mediaID: id, locale: "zh", words: words)
        let clip = Clip(mediaID: id, start: .zero, duration: Time(seconds: 10))
        let timeline = clip.timelineWords(file, trackID: UUID())
        let doc = TranscriptDocument(timeline: timeline, source: nil, files: [id: file], rate: .fps30)
        XCTAssertEqual(doc.words.map(\.text), text)
        let expected: [Int?] = [nil, 0, 1, 2, 2, 0, 0, nil, 4, nil]
        for i in expected.indices.reversed() {
            XCTAssertEqual(doc.playingWord(at: Time(seconds: Double(i))), expected[i], "Seek to \(i)")
        }
        for i in text.indices {
            let range = doc.ranges[i]
            XCTAssertEqual((doc.text as NSString).substring(with: range), text[i])
            XCTAssertEqual(doc.tapSelection(at: NSMaxRange(range) - 1), i...i)
        }
        XCTAssertEqual(doc.selection(NSUnionRange(doc.ranges[1], doc.ranges[4])), 1...4)
        let source = TranscriptDocument(timeline: timeline, source: id, files: [id: file], rate: .fps30)
        XCTAssertNil(source.playingWord(at: Time(seconds: 2)))
    }

    func testPartialConfirmationMatchesFullRebuildAcrossRepeatsCutsAndReverse() {
        let a = UUID(), b = UUID()
        let words = (0..<8).map {
            TranscriptWord(text: "Word", start: Time(seconds: Double($0)), duration: Time(seconds: 1), speaker: 0)
        }
        let first = Transcript(mediaID: a, locale: "en", words: words)
        let second = Transcript(mediaID: b, locale: "en", words: words)
        let clip = Clip(mediaID: a, start: .zero, duration: Time(seconds: 8))
        var reverse = Clip(mediaID: a, start: Time(seconds: 8), duration: Time(seconds: 8))
        reverse.reversed = true
        let other = Clip(mediaID: b, start: Time(seconds: 16), duration: Time(seconds: 8))
        let timeline = clip.timelineWords(first, trackID: UUID())
            + reverse.timelineWords(first, trackID: UUID()).filter { $0.index != 5 }
            + other.timelineWords(second, trackID: UUID())
        let inferred = [a: Set(words.indices), b: Set(words.indices)]
        for source in [a, nil] {
            let initial = TranscriptDocument(timeline: timeline, source: source, files: [a: first, b: second],
                                             rate: .fps30, inferred: inferred)
            for part in initial.detected {
                for start in part {
                    for end in start...part.upperBound {
                        let selected = start...end
                        var expected = initial, fast = initial, pending = inferred
                        for (id, indices) in initial.sourceWords(in: selected) {
                            pending[id]?.subtract(indices)
                        }
                        expected.updateDetected(pending)
                        fast.confirmDetected(selected)
                        XCTAssertEqual(fast.detected, expected.detected)
                        XCTAssertEqual(fast.id, initial.id)
                    }
                }
            }
        }
    }
}
