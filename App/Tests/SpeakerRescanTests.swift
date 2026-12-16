import EditorCore
import XCTest
@testable import Editor

final class SpeakerRescanTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var folder: URL { root.appendingPathComponent("Transcripts") }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    func testSecondScanCannotTeachItselfAnAmbiguousWord() {
        typealias Observation = (reading: SpeakerReading, speaker: Int?)
        func sample(_ pitch: Double, _ brightness: Double = -13, _ id: Int? = nil) -> Observation {
            (SpeakerReading(pitch: pitch, brightness: brightness, level: -20), id)
        }
        var words = Array(repeating: sample(1), count: 20)
        words += Array(repeating: sample(2.25), count: 3)
        words += Array(repeating: sample(4.5, -5, 7), count: 3)
        words.append(sample(3.5))
        words += Array(repeating: sample(11), count: 5)
        let first = SpeakerReading.labels(words, reserved: [], inferred: [])
        XCTAssertNil(first[26])
        var guesses = Set<Int>()
        for i in words.indices where words[i].speaker == nil && first[i] != nil {
            words[i].speaker = first[i]
            guesses.insert(i)
        }
        XCTAssertEqual(SpeakerReading.labels(words, reserved: [])[26], 0)
        XCTAssertEqual(SpeakerReading.labels(words, reserved: [], inferred: guesses), first)
        // The user explicitly confirms just three examples of speaker 0.
        guesses.subtract(20...22)
        XCTAssertEqual(SpeakerReading.labels(words, reserved: [], inferred: guesses)[26], 0)
    }

    func testOnlyNewNumbersAreInferredAndExplicitConfirmationIsWordSpecific() throws {
        let store = TranscriptStore(folder: folder)
        let id = UUID()
        let words = (0..<4).map {
            TranscriptWord(text: "word", start: Time(seconds: Double($0)), duration: Time(seconds: 1))
        }
        var t = Transcript(mediaID: id, locale: "en", words: words)
        t.words[0].speaker = 0
        t.words[1].speakerCleared = true
        try store.saveDetected([id: t], streams: [id: [1]], chosen: [id])
        t.words[2].speaker = 0
        t.words[3].speaker = 0
        try store.saveDetected([id: t], inferred: true)
        XCTAssertEqual(store.inferredSpeakerWords[id], [2, 3])
        t.words[3].text = "corrected"
        try store.save(t)
        XCTAssertEqual(store.inferredSpeakerWords[id], [2, 3])
        try store.saveDetected([id: t], editedSpeakers: [id: [2]])
        XCTAssertEqual(store.inferredSpeakerWords[id], [3])
        let reopened = TranscriptStore(folder: folder)
        XCTAssertTrue(reopened.inferredSpeakerWords.isEmpty)
        XCTAssertEqual(reopened.transcript(id), t)
        XCTAssertEqual(reopened.confirmedMicrophones[id], [1])
        t.words[3].duration = Time(seconds: 0.5)
        try store.save(t)
        XCTAssertNil(store.inferredSpeakerWords[id])
    }

    func testFailedConfirmationAndMicrophoneChange() throws {
        let store = TranscriptStore(folder: folder)
        let id = UUID()
        let word = TranscriptWord(text: "one", start: .zero, duration: Time(seconds: 1), speaker: 0)
        var t = Transcript(mediaID: id, locale: "en", words: [word])
        try store.saveDetected([id: t], streams: [id: [0]], inferred: true)
        let other = TranscriptStore(folder: folder)
        t.words[0].text = "two"
        try other.save(t)
        XCTAssertThrowsError(try store.saveDetected([id: t], editedSpeakers: [id: [0]]))
        XCTAssertEqual(store.inferredSpeakerWords[id], [0])
        t.words[0].text = "one"
        try other.save(t)
        try store.save(t, streams: [1])
        XCTAssertNil(store.inferredSpeakerWords[id])
    }

    func testVersionSwapKeepsIdenticalWordsConfirmedOnlyOnTheirRecording() throws {
        var original = Project(name: "Original")
        original.media = ["a.wav", "b.wav"].map {
            MediaItem(name: $0, kind: .audio, fileName: $0, duration: Time(seconds: 1))
        }
        var swapped = original
        swapped.media[0].fileName = "b.wav"
        swapped.media[1].fileName = "a.wav"
        let store = TranscriptStore(folder: folder, media: original.media)
        let first = original.media[0].id, second = original.media[1].id
        let word = TranscriptWord(text: "yes", start: .zero, duration: Time(seconds: 1), speaker: 0)
        func detectAndConfirm(_ id: UUID) throws {
            for source in [first, second] {
                let t = Transcript(mediaID: source, locale: "en", words: [word])
                try store.saveDetected([source: t], streams: [source: [0]], inferred: true)
                if source == id { try store.saveDetected([source: t], editedSpeakers: [source: [0]]) }
            }
        }
        try detectAndConfirm(first)
        try store.followRelinkHistory(from: original, to: swapped)
        XCTAssertTrue(store.all.isEmpty)
        XCTAssertTrue(store.inferredSpeakerWords.isEmpty)
        try detectAndConfirm(second)
        try store.followRelinkHistory(from: swapped, to: original)
        XCTAssertEqual(store.inferredSpeakerWords, [second: [0]])
        try store.followRelinkHistory(from: original, to: swapped)
        XCTAssertEqual(store.inferredSpeakerWords, [first: [0]])
    }

    func testGuessesFollowOnlyTheSameRecordingThroughOptimizationAndRelink() throws {
        let store = TranscriptStore(folder: folder)
        let id = UUID()
        let word = TranscriptWord(text: "one", start: .zero, duration: Time(seconds: 1), speaker: 0)
        let t = Transcript(mediaID: id, locale: "en", words: [word])
        try store.saveDetected([id: t], inferred: true)
        try store.useOptimizedCopy(id, from: "a.mov", to: "b.mov")
        XCTAssertEqual(store.inferredSpeakerWords[id], [0])
        try store.archiveForRelink(id, from: "b.mov", restoring: "other.mov")
        XCTAssertNil(store.inferredSpeakerWords[id])
        try store.save(t)
        try store.archiveForRelink(id, from: "other.mov", restoring: "a.mov")
        XCTAssertEqual(store.inferredSpeakerWords[id], [0])
        try store.archiveForRelink(id, from: "a.mov", restoring: "other.mov")
        XCTAssertNil(store.inferredSpeakerWords[id])
    }

    func testConfirmingDetectedWordsIsSessionOnlyLocalAndReversible() throws {
        let store = TranscriptStore(folder: folder)
        let words = [0, 1, 1].enumerated().map {
            TranscriptWord(text: "word", start: Time(seconds: Double($0.offset)),
                           duration: Time(seconds: 1), speaker: $0.element)
        }
        let a = Transcript(mediaID: UUID(), locale: "en", words: words)
        let b = Transcript(mediaID: UUID(), locale: "en", words: words)
        let id = a.mediaID
        try store.saveDetected([id: a, b.mediaID: b], streams: [id: [1]], chosen: [id], inferred: true)
        let url = folder.appendingPathComponent(id.uuidString + ".json")
        let before = try Data(contentsOf: url)
        XCTAssertNil(store.confirmSpeaker(0, in: id, words: [0, 1]))
        XCTAssertNil(store.confirmSpeaker(1, in: id, words: [1, 3]))
        let token = try XCTUnwrap(store.confirmSpeaker(1, in: id, words: [1, 2]))
        XCTAssertEqual(store.inferredSpeakerWords[id], [0])
        XCTAssertNil(store.confirmSpeaker(1, in: id, words: [2]))
        XCTAssertEqual(store.inferredSpeakerWords[b.mediaID], [0, 1, 2])
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertEqual(store.confirmedMicrophones[id], [1])
        XCTAssertTrue(store.undoConfirmation(token))
        XCTAssertFalse(store.undoConfirmation(token))
        XCTAssertEqual(store.inferredSpeakerWords[id], [0, 1, 2])
        let last = try XCTUnwrap(store.confirmSpeaker(1, in: id, words: [1]))
        try store.saveDetected([id: a], editedSpeakers: [id: [1, 2]])
        XCTAssertFalse(store.undoConfirmation(last))
        XCTAssertEqual(store.inferredSpeakerWords[id], [0])
    }
}
