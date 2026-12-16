import EditorCore
import XCTest
@testable import Editor

final class SpeakerRescanTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var folder: URL { root.appendingPathComponent("Transcripts") }

    override func tearDown() {
        try? FileManager.default.removeItem(at: SpeakerReviewReceipt.directory(root))
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    func testPreparedReviewKeepsFreshConfirmationsAndWordsAcrossWindows() async throws {
        let id = UUID()
        let word = TranscriptWord(text: "Hi", start: .zero, duration: Time(seconds: 0.3), speaker: 0)
        let first = Transcript(mediaID: id, locale: "en", words: [word], speakers: ["Alex"])
        let owner = TranscriptStore(folder: folder)
        try owner.saveDetected([id: first], streams: [id: [0, 1]], chosen: [id], inferred: true)
        let prepared = try await TranscriptStore.prepare(folder: folder)
        let initial = TranscriptStore(folder: folder, prepared: prepared)
        XCTAssertEqual(initial.inferredSpeakerWords[id], [0])
        XCTAssertEqual(initial.confirmedMicrophones[id], [0, 1])

        let undo = try XCTUnwrap(owner.confirmSpeaker(0, in: id, words: [0]))
        let confirmed = TranscriptStore(folder: folder, prepared: prepared)
        XCTAssertNil(confirmed.inferredSpeakerWords[id])
        let reviewed = try await TranscriptStore.prepare(folder: folder)
        XCTAssertTrue(owner.undoConfirmation(undo))
        XCTAssertEqual(TranscriptStore(folder: folder, prepared: reviewed).inferredSpeakerWords[id], [0])

        var second = first
        second.words[0].text = "No"
        second.speakers = ["Sam"]
        try owner.saveDetected([id: second], streams: [id: [1]], chosen: [id])
        let current = TranscriptStore(folder: folder, prepared: reviewed)
        XCTAssertEqual(current.transcript(id), second)
        XCTAssertEqual(current.confirmedMicrophones[id], [1])
        XCTAssertThrowsError(try initial.checkCurrent([id]))
    }

    func testPreparationCannotReviveADeletedFileOrCrossProjects() async throws {
        let id = UUID()
        let file = Transcript(mediaID: id, locale: "en", words: [
            TranscriptWord(text: "Test", start: .zero, duration: Time(seconds: 0.4), speaker: 0)
        ])
        try TranscriptStore(folder: folder).save(file, streams: [0])
        let prepared = try await TranscriptStore.prepare(folder: folder)
        let other = root.appendingPathComponent("Other")
        XCTAssertNil(TranscriptStore(folder: other, prepared: prepared).transcript(id))
        try FileManager.default.removeItem(at: folder.appendingPathComponent(id.uuidString + ".json"))
        XCTAssertNil(TranscriptStore(folder: folder, prepared: prepared).transcript(id))

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await TranscriptStore.prepare(folder: folder)
        }
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled loading still delivered an open request")
        } catch is CancellationError {}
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
        XCTAssertEqual(reopened.inferredSpeakerWords[id], [3])
        XCTAssertEqual(reopened.transcript(id), t)
        XCTAssertEqual(reopened.confirmedMicrophones[id], [1])
        t.words[3].duration = Time(seconds: 0.5)
        try store.save(t)
        XCTAssertEqual(store.inferredSpeakerWords[id], [3])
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
        XCTAssertThrowsError(try store.save(t, streams: [1]))
        XCTAssertNotNil(other.confirmSpeaker(0, in: id, words: [0]))
        try other.save(t, streams: [1])
        XCTAssertEqual(other.inferredSpeakerWords[id], [0])
        XCTAssertEqual(TranscriptStore(folder: folder).inferredSpeakerWords[id], [0])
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
        let reopened = TranscriptStore(folder: folder, media: swapped.media)
        try reopened.followRelinkHistory(from: swapped, to: original)
        XCTAssertEqual(reopened.inferredSpeakerWords, [second: [0]])
        let undo = TranscriptStore(folder: folder, media: original.media)
        try undo.followRelinkHistory(from: original, to: swapped)
        XCTAssertEqual(undo.inferredSpeakerWords, [first: [0]])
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

    func testConfirmingDetectedWordsIsLocalAndReversible() throws {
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

    func testReviewIsBoundToRecordingAndNotPortableAsTranscriptJSON() throws {
        let media = MediaItem(name: "Take", kind: .audio, fileName: "take.wav", duration: Time(seconds: 4))
        let id = media.id
        let recordings = root.appendingPathComponent("Media")
        let audio = recordings.appendingPathComponent(media.fileName)
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
        try Data("first take".utf8).write(to: audio)
        let store = TranscriptStore(folder: folder, media: [media])
        let word = TranscriptWord(text: "Confidential discussion", start: .zero, duration: Time(seconds: 1), speaker: 0)
        var t = Transcript(mediaID: id, locale: "en", words: [word])
        t.speakers = ["Private name"]
        try store.saveDetected([id: t], streams: [id: [2]], chosen: [id], inferred: true)
        XCTAssertNotNil(store.confirmSpeaker(0, in: id, words: [0]))
        let reopened = TranscriptStore(folder: folder, media: [media])
        XCTAssertNil(reopened.inferredSpeakerWords[id])
        let json = folder.appendingPathComponent(id.uuidString + ".json")
        let data = try Data(contentsOf: json)
        let receipt = try XCTUnwrap(SpeakerReviewReceipt(json, source: media.fileName, data: data, count: 1))
        let binary = try Data(contentsOf: receipt.file)
        XCTAssertEqual(binary.count, 33)
        XCTAssertNil(binary.range(of: Data(t.speakers[0].utf8)))
        XCTAssertNil(binary.range(of: Data(t.words[0].text.utf8)))
        // A copied transcript and old private receipt must not prove review.
        let copy = root.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: SpeakerReviewReceipt.directory(copy)) }
        let destination = copy.appendingPathComponent("Transcripts")
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: folder, to: destination)
        try FileManager.default.copyItem(at: SpeakerReviewReceipt.directory(root),
                                         to: SpeakerReviewReceipt.directory(copy))
        XCTAssertEqual(TranscriptStore(folder: destination, media: [media]).inferredSpeakerWords[id], [0])
        // Same filename, same track numbers, different take.
        try Data("other take".utf8).write(to: audio, options: .atomic)
        XCTAssertThrowsError(try reopened.save(t))
        let changed = TranscriptStore(folder: folder, media: [media])
        XCTAssertEqual(changed.inferredSpeakerWords[id], [0])
        XCTAssertEqual(changed.transcript(id), t)
        XCTAssertEqual(changed.confirmedMicrophones[id], [2])
        // Unlike an edit or optimisation, a true relink can replace lost media.
        try reopened.archiveForRelink(id, from: media.fileName, restoring: "unrelated.wav")
        XCTAssertNil(reopened.transcript(id))
        try reopened.archiveForRelink(id, from: "unrelated.wav", restoring: media.fileName)
        XCTAssertEqual(reopened.transcript(id), t)
        XCTAssertEqual(reopened.inferredSpeakerWords[id], [0])
    }

    func testConcurrentConfirmationsCannotSilentlyEraseEachOther() throws {
        let store = TranscriptStore(folder: folder)
        let id = UUID()
        let words = (0..<11).map { TranscriptWord(text: "a", start: Time(seconds: Double($0)),
                                                   duration: Time(seconds: 1), speaker: 0) }
        let t = Transcript(mediaID: id, locale: "en", words: words)
        try store.saveDetected([id: t], inferred: true)
        let stale = TranscriptStore(folder: folder)
        let token = try XCTUnwrap(store.confirmSpeaker(0, in: id, words: [1, 8]))
        XCTAssertNil(stale.confirmSpeaker(0, in: id, words: [0]))
        XCTAssertThrowsError(try stale.save(t))
        stale.remove(id)
        let latest = TranscriptStore(folder: folder)
        XCTAssertEqual(latest.inferredSpeakerWords[id], Set(words.indices).subtracting([1, 8]))
        let newer = try XCTUnwrap(latest.confirmSpeaker(0, in: id, words: [9]))
        XCTAssertFalse(store.undoConfirmation(token))
        XCTAssertEqual(TranscriptStore(folder: folder).inferredSpeakerWords[id], Set(words.indices).subtracting([1, 8, 9]))
        XCTAssertTrue(latest.undoConfirmation(newer))
        XCTAssertEqual(TranscriptStore(folder: folder).inferredSpeakerWords[id], Set(words.indices).subtracting([1, 8]))
    }

    func testCorruptOrMissingProofKeepsLabelsButRequiresReviewAndSupportsRepair() throws {
        let store = TranscriptStore(folder: folder)
        let id = UUID()
        var t = Transcript(mediaID: id, locale: "en", words: [
            TranscriptWord(text: "a", start: .zero, duration: Time(seconds: 1), speaker: 0),
            TranscriptWord(text: "b", start: Time(seconds: 1), duration: Time(seconds: 1))
        ])
        t.speakers = ["Host"]
        t.words[1].speakerCleared = true
        try store.save(t)
        let json = folder.appendingPathComponent(id.uuidString + ".json")
        let data = try Data(contentsOf: json)
        let receipt = try XCTUnwrap(SpeakerReviewReceipt(json, source: nil, data: data, count: 2))
        var corrupt = try Data(contentsOf: receipt.file)
        corrupt[0] ^= 1
        try corrupt.write(to: receipt.file, options: .atomic)
        XCTAssertThrowsError(try store.save(t))
        let damaged = TranscriptStore(folder: folder)
        XCTAssertEqual(damaged.transcript(id), t)
        XCTAssertEqual(damaged.inferredSpeakerWords[id], [0])
        XCTAssertNotNil(damaged.confirmSpeaker(0, in: id, words: [0]))
        XCTAssertNil(TranscriptStore(folder: folder).inferredSpeakerWords[id])
        try data.write(to: json, options: .atomic)
        XCTAssertEqual(TranscriptStore(folder: folder).inferredSpeakerWords[id], [0])
        try FileManager.default.removeItem(at: receipt.file)
        let imported = TranscriptStore(folder: folder)
        XCTAssertEqual(imported.transcript(id), t)
        XCTAssertEqual(imported.inferredSpeakerWords[id], [0])
        try FileManager.default.createDirectory(at: receipt.file, withIntermediateDirectories: true)
        XCTAssertNil(imported.confirmSpeaker(0, in: id, words: [0]))
        XCTAssertEqual(imported.inferredSpeakerWords[id], [0])
    }

    @MainActor
    func testDelayedSpeakerSaveRequiresTheSameSelectionAndWindow() async throws {
        let id = UUID(), store = TranscriptStore(folder: folder)
        let words = (0..<12).map {
            TranscriptWord(text: "Word", start: Time(seconds: Double($0)), duration: Time(seconds: 1), speaker: 0)
        }
        let original = Transcript(mediaID: id, locale: "en", words: words)
        try store.saveDetected([id: original], streams: [id: [1]], chosen: [id], inferred: true)
        var changed = original
        changed.words[1].speaker = 2
        do {
            try await store.saveReviewed([id: changed], edited: [id: [1]]) { false }
            XCTFail("The timeline or selection changed before publication")
        } catch {}
        XCTAssertEqual(store.transcript(id), original)
        let other = TranscriptStore(folder: folder)
        do {
            try await store.saveReviewed([id: changed], edited: [id: [1]]) {
                XCTAssertNotNil(other.confirmSpeaker(0, in: id, words: [4]))
                return true
            }
            XCTFail("A different window confirmed words during staging")
        } catch {}
        let latest = TranscriptStore(folder: folder)
        XCTAssertEqual(latest.transcript(id), original)
        XCTAssertEqual(latest.inferredSpeakerWords[id], Set(words.indices).subtracting([4]))
        try await latest.saveReviewed([id: changed], edited: [id: [1]]) { true }
        let reopened = TranscriptStore(folder: folder)
        XCTAssertEqual(reopened.transcript(id), changed)
        XCTAssertEqual(reopened.confirmedMicrophones[id], [1])
        XCTAssertEqual(reopened.inferredSpeakerWords[id], Set(words.indices).subtracting([1, 4]))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.hasPrefix(".speakers-") })
    }

    @MainActor
    func testCancelledOrLocallySupersededReviewNeverPublishes() async throws {
        let id = UUID(), store = TranscriptStore(folder: folder)
        let word = TranscriptWord(text: "Test", start: .zero, duration: Time(seconds: 1), speaker: 1)
        let original = Transcript(mediaID: id, locale: "en", words: [word])
        try store.saveDetected([id: original], inferred: true)
        var changed = original
        changed.words[0].speaker = 0
        let task = Task { @MainActor in
            try await store.saveReviewed([id: changed], edited: [id: [0]]) { true }
        }
        task.cancel()
        do { try await task.value; XCTFail("Closing the panel must cancel publication") }
        catch is CancellationError {}
        do {
            try await store.saveReviewed([id: changed], edited: [id: [0]]) {
                XCTAssertNotNil(store.confirmSpeaker(1, in: id, words: [0]))
                return true
            }
            XCTFail("Local speaker confirmation changed")
        } catch {}
        let current = TranscriptStore(folder: folder)
        XCTAssertEqual(current.transcript(id), original)
        XCTAssertNil(current.inferredSpeakerWords[id])
    }
}
