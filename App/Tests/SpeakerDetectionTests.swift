import EditorCore
import XCTest
@testable import Editor

final class SpeakerDetectionTests: XCTestCase {
    private func sample(_ id: UUID, text: String = "Hello") -> Transcript {
        Transcript(mediaID: id, locale: "en", words: [
            TranscriptWord(text: text, start: .zero, duration: Time(seconds: 0.4))
        ])
    }

    func testUnlabelledPassKeepsNewTimelineWordsWithoutOverwritingManualClears() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TranscriptStore(folder: folder)
        let old = UUID(), fresh = UUID(), outside = UUID()
        var corrected = sample(old, text: "Corrected")
        corrected.words[0].speakerCleared = true
        try store.save(corrected)
        let notice = try EditorModel.publishSpeakerDetection(
            [old: sample(old), fresh: sample(fresh), outside: sample(outside)], hasSpeaker: false,
            timelineMedia: [old, fresh], inputs: [old, fresh, outside], to: store)
        XCTAssertTrue(notice?.contains("Transcript") == true)
        XCTAssertEqual(store.all, [old: corrected, fresh: sample(fresh)])
        XCTAssertEqual(TranscriptStore(folder: folder).all, store.all)
    }

    func testNoTimelineSpeechAndStaleUnlabelledPassWriteNothing() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TranscriptStore(folder: folder)
        let id = UUID(), other = UUID()
        let notice = try EditorModel.publishSpeakerDetection(
            [id: sample(id)], hasSpeaker: false, timelineMedia: [], inputs: [id], to: store)
        XCTAssertTrue(notice?.contains("No speech") == true)
        XCTAssertTrue(store.all.isEmpty)
        let correction = sample(other, text: "New")
        try TranscriptStore(folder: folder).save(correction)
        XCTAssertThrowsError(try EditorModel.publishSpeakerDetection(
            [id: sample(id)], hasSpeaker: false, timelineMedia: [id], inputs: [id, other], to: store))
        XCTAssertTrue(store.all.isEmpty)
        XCTAssertEqual(TranscriptStore(folder: folder).all, [other: correction])
    }

    func testReliableLabelsStillAllowCaptionGeneration() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TranscriptStore(folder: folder)
        let id = UUID()
        var labelled = sample(id)
        labelled.words[0].speaker = 0
        labelled.speakers = ["Speaker 1"]
        XCTAssertNil(try EditorModel.publishSpeakerDetection(
            [id: labelled], hasSpeaker: true, timelineMedia: [id], inputs: [id], to: store))
        XCTAssertEqual(TranscriptStore(folder: folder).all[id], labelled)
    }

    func testBlankAndNumberedPaddingDoNotReserveVoices() {
        let id = UUID()
        var names = Array(repeating: " ", count: 64)
        names[0] = ""
        names[1] = " Speaker 2\n"
        names[63] = " Kai "
        let file = Transcript(mediaID: id, locale: "en", words: [], speakers: names)
        XCTAssertEqual(EditorModel.reservedSpeakerIDs(in: [id: file], observed: [63]), [63])
    }

    func testReturningVoiceCanReuseOnlyAnObservedUnnamedNumber() {
        let words = [0, 1, 2].map { id in
            TranscriptWord(text: "Hi", start: Time(seconds: Double(id)), duration: Time(seconds: 0.5), speaker: id)
        }
        let file = Transcript(mediaID: UUID(), locale: "en", words: words, speakers: ["Speaker 1", "", ""])
        let other = Transcript(mediaID: UUID(), locale: "en", words: [], speakers: ["", " Sam "])
        let files = [file.mediaID: file, other.mediaID: other]
        XCTAssertEqual(EditorModel.reservedSpeakerIDs(in: files, observed: [0, 1]), [1, 2])
        XCTAssertEqual(EditorModel.reservedSpeakerIDs(in: files, observed: []), [0, 1, 2])
    }

    func testSharedNumberStaysReservedWhenOnlyOneRecordingWasMeasured() {
        let a = UUID(), b = UUID()
        var first = sample(a), offTimeline = sample(b)
        first.words[0].speaker = 5
        offTimeline.words[0].speaker = 5
        let reserved = EditorModel.reservedSpeakerIDs(in: [a: first, b: offTimeline], observed: [5])
        XCTAssertEqual(reserved, [5])
        let reading = SpeakerReading(pitch: 3, brightness: -10, level: -20, sourceID: a)
        let words: [(SpeakerReading, Int?)] = [(reading, 5), (reading, nil), (reading, nil)]
        XCTAssertEqual(SpeakerReading.labels(words, reserved: reserved), [5, nil, nil])
        XCTAssertEqual(SpeakerReading.labels(words, reserved: []), [5, 5, 5])
    }

    func testEmptyRecognitionLeavesSourceAvailableForRetry() {
        let id = UUID()
        let locale = Locale(identifier: "en-US")
        let blank = TranscribedWord(text: "  \n", start: .zero, duration: Time(seconds: 0.5))
        let word = TranscribedWord(text: "Hello", start: .zero, duration: Time(seconds: 1))
        XCTAssertNil(EditorModel.transcriptForSpeakerDetection(mediaID: id, locale: locale, heard: []))
        XCTAssertNil(EditorModel.transcriptForSpeakerDetection(mediaID: id, locale: locale, heard: [blank]))
        let file = EditorModel.transcriptForSpeakerDetection(mediaID: id, locale: locale, heard: [blank, word])
        XCTAssertEqual(file?.mediaID, id)
        XCTAssertEqual(file?.locale, locale.identifier)
        XCTAssertEqual(file?.words.map(\.text), ["Hello"])
    }
}
