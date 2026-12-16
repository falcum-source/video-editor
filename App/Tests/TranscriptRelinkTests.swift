import EditorCore
import XCTest
@testable import Editor

final class TranscriptRelinkTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var folder: URL { root.appendingPathComponent("Transcripts") }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    func testNewImportKeepsTheSameWordsAndMicrophonesThroughUndoRedo() throws {
        let project = Project(name: "Empty")
        let store = TranscriptStore(folder: folder, media: project.media)
        var history = History(project)
        let item = MediaItem(name: "Guest", kind: .audio, fileName: "guest.wav", duration: Time(seconds: 1))
        history.perform("Import") { $0.media.append(item) }
        store.rememberAddedMedia(history.project.media)
        let word = TranscriptWord(text: "Edited", start: .zero, duration: item.duration, speaker: 0)
        let file = Transcript(mediaID: item.id, locale: "en", words: [word], speakers: ["Kai"])
        try store.saveDetected([item.id: file], streams: [item.id: [0]], chosen: [item.id])
        let data = try Data(contentsOf: folder.appendingPathComponent(item.id.uuidString + ".json"))
        XCTAssertEqual(try JSONDecoder().decode(StoredTranscript.self, from: data).source, item.fileName)
        let imported = history.project
        history.undo()
        try store.followRelinkHistory(from: imported, to: history.project)
        history.redo()
        try store.followRelinkHistory(from: project, to: history.project)
        XCTAssertEqual(store.transcript(item.id), file)
        XCTAssertEqual(store.confirmedMicrophones[item.id], [0])
        XCTAssertEqual(TranscriptStore(folder: folder, media: imported.media).transcript(item.id), file)
    }

    func testUndoAndRedoSwapOnlyThisRecordingsCorrectionsAndMicChoices() throws {
        let store = TranscriptStore(folder: folder)
        let id = UUID()
        let word = TranscriptWord(text: "Original", start: .zero, duration: Time(seconds: 1), speaker: 0)
        var first = Transcript(mediaID: id, locale: "en", words: [word], speakers: ["Kai"])
        try store.saveDetected([id: first], streams: [id: [1]], chosen: [id])
        try store.archiveForRelink(id, from: "a.mov")
        var second = first
        second.words[0].text = "Replacement"
        second.words[0].speaker = nil
        second.words[0].speakerCleared = true
        try store.save(second, streams: [0])
        try store.archiveForRelink(id, from: "b.mov", restoring: "a.mov")
        XCTAssertEqual(store.transcript(id), first)
        XCTAssertEqual(store.confirmedMicrophones[id], [1])
        first.words[0].text = "Corrected after Undo"
        try store.save(first)
        try store.archiveForRelink(id, from: "a.mov", restoring: "b.mov")
        XCTAssertEqual(store.transcript(id), second)
        XCTAssertEqual(store.sourceStreams(id), [0])
        XCTAssertNil(store.confirmedMicrophones[id])
        try store.archiveForRelink(id, from: "b.mov", restoring: "a.mov")
        let reopened = TranscriptStore(folder: folder)
        XCTAssertEqual(reopened.transcript(id), first)
        XCTAssertEqual(reopened.confirmedMicrophones[id], [1])
        let backups = root.appendingPathComponent("Previous Transcripts")
        let files = try FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(Transcript.decode(try Data(contentsOf: XCTUnwrap(files.first))), second)
    }

    func testFirstTranscriptAfterRelinkFollowsSourceAcrossHistory() throws {
        let store = TranscriptStore(folder: folder)
        let item = MediaItem(name: "Audio", kind: .audio, fileName: "a.wav", duration: Time(seconds: 2))
        let id = item.id
        var before = Project(name: "Interview")
        before.media = [item]
        var history = History(before)
        try store.archiveForRelink(id, from: item.fileName)
        history.perform("Relink") { $0.media[0].fileName = "b.wav" }
        let replacement = history.project
        let detected = Transcript(mediaID: id, locale: "en", words: [], speakers: ["Taylor"])
        try store.saveDetected([id: detected], streams: [id: [1]], chosen: [id])
        history.undo()
        try store.followRelinkHistory(from: replacement, to: history.project)
        XCTAssertNil(store.transcript(id))
        XCTAssertNil(store.sourceStreams(id))
        history.redo()
        try store.followRelinkHistory(from: before, to: history.project)
        XCTAssertEqual(store.transcript(id), detected)
        XCTAssertEqual(store.confirmedMicrophones[id], [1])

        let other = TranscriptStore(folder: folder)
        var corrected = detected
        corrected.speakers = ["Revised"]
        try other.save(corrected)
        XCTAssertThrowsError(try store.followRelinkHistory(from: replacement, to: before))
        XCTAssertEqual(TranscriptStore(folder: folder).transcript(id), corrected)
    }

    func testRestoreTwoSourcesPreflightsBothAndRecoversAnInterruptedSave() throws {
        var a = Project(name: "First")
        a.media = ["a", "b"].map {
            MediaItem(name: $0, kind: .audio, fileName: $0 + ".wav", duration: Time(seconds: 2))
        }
        var b = a
        for i in b.media.indices { b.media[i].fileName = "new-\(i).wav" }
        let store = TranscriptStore(folder: folder, media: a.media)
        let ids = a.media.map(\.id)
        let first = ids.map { Transcript(mediaID: $0, locale: "en", words: [], speakers: ["First"]) }
        let second = ids.map { Transcript(mediaID: $0, locale: "en", words: [], speakers: ["Second"]) }
        for i in ids.indices {
            try store.saveDetected([ids[i]: first[i]], streams: [ids[i]: [1]], chosen: [ids[i]])
        }
        try store.followRelinkHistory(from: a, to: b)
        for i in ids.indices { try store.save(second[i], streams: [0]) }

        let backups = root.appendingPathComponent("Previous Transcripts")
        let files = try FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)
        let damaged = try XCTUnwrap(files.first { $0.lastPathComponent.hasPrefix(ids[1].uuidString) })
        let bytes = try Data(contentsOf: damaged)
        try Data("broken".utf8).write(to: damaged)
        XCTAssertThrowsError(try store.followRelinkHistory(from: b, to: a))
        let onDisk = TranscriptStore(folder: folder)
        for i in ids.indices {
            XCTAssertEqual(store.transcript(ids[i]), second[i])
            XCTAssertEqual(onDisk.transcript(ids[i]), second[i])
        }
        try bytes.write(to: damaged)
        try store.followRelinkHistory(from: b, to: a)
        // The app stopped before saving project A. The last saved project still points to B.
        let reopened = TranscriptStore(folder: folder, media: b.media)
        for i in ids.indices {
            XCTAssertEqual(reopened.transcript(ids[i]), second[i])
            XCTAssertEqual(reopened.sourceStreams(ids[i]), [0])
            XCTAssertNil(reopened.confirmedMicrophones[ids[i]])
        }
        try reopened.followRelinkHistory(from: b, to: a)
        for i in ids.indices {
            XCTAssertEqual(reopened.transcript(ids[i]), first[i])
            XCTAssertEqual(reopened.confirmedMicrophones[ids[i]], [1])
        }
    }

    func testReopenFindsOriginalWhenReplacementHadNoTranscript() throws {
        let item = MediaItem(name: "Audio", kind: .audio, fileName: "a.wav", duration: Time(seconds: 2))
        let store = TranscriptStore(folder: folder, media: [item])
        let first = Transcript(mediaID: item.id, locale: "en", words: [], speakers: ["First"])
        try store.save(first)
        try store.archiveForRelink(item.id, from: item.fileName, restoring: "b.wav")
        XCTAssertNil(store.transcript(item.id))
        let reopened = TranscriptStore(folder: folder, media: [item])
        XCTAssertEqual(reopened.transcript(item.id), first)
    }

    func testOptimizationSharesCorrectionsButNotWithOtherRecordings() throws {
        let item = MediaItem(name: "Camera", kind: .video, fileName: "camera.mov", duration: Time(seconds: 2))
        let id = item.id
        var original = Project(name: "Interview")
        original.media = [item]
        var optimized = original
        optimized.media[0].fileName = "constant.mov"
        var other = original
        other.media[0].fileName = "other.mov"

        let store = TranscriptStore(folder: folder, media: original.media)
        let word = TranscriptWord(text: "First", start: .zero, duration: Time(seconds: 1), speaker: 1)
        var transcript = Transcript(mediaID: id, locale: "en", words: [word], speakers: ["Kai", "Bea"])
        try store.saveDetected([id: transcript], streams: [id: [0, 2]], chosen: [id])
        try store.useOptimizedCopy(id, from: item.fileName, to: optimized.media[0].fileName)
        let file = folder.appendingPathComponent(id.uuidString + ".json")
        let archived = try JSONDecoder().decode(StoredTranscript.self, from: Data(contentsOf: file))
        XCTAssertEqual(archived.source, optimized.media[0].fileName)
        XCTAssertEqual(archived.value, transcript)
        XCTAssertTrue(archived.confirmed)

        transcript.words[0].text = "Updated after optimisation"
        try store.save(transcript)
        // Reopen the older project before a pending save. Both copies still
        // refer to the same audio and must keep the editor's latest correction.
        let reopened = TranscriptStore(folder: folder, media: original.media)
        XCTAssertEqual(reopened.transcript(id), transcript)
        XCTAssertEqual(reopened.confirmedMicrophones[id], [0, 2])
        transcript.words[0].speaker = nil
        transcript.words[0].speakerCleared = true
        try reopened.save(transcript)
        try reopened.followRelinkHistory(from: original, to: optimized)
        XCTAssertEqual(reopened.transcript(id), transcript)
        try reopened.followRelinkHistory(from: optimized, to: other)
        XCTAssertNil(reopened.transcript(id))
        XCTAssertNil(reopened.sourceStreams(id))
        try reopened.followRelinkHistory(from: other, to: original)
        XCTAssertEqual(reopened.transcript(id), transcript)
        XCTAssertEqual(reopened.confirmedMicrophones[id], [0, 2])
        let restored = try JSONDecoder().decode(StoredTranscript.self, from: Data(contentsOf: file))
        XCTAssertEqual(restored.source, item.fileName)
    }

    func testTranscriptFirstCreatedAfterOptimizationAndLaterReoptimized() throws {
        let id = UUID()
        let store = TranscriptStore(folder: folder)
        try store.useOptimizedCopy(id, from: "first.mov", to: "second.mov")
        let latest = Transcript(mediaID: id, locale: "en", words: [], speakers: ["Kai"])
        try store.save(latest, streams: [1])
        try store.useOptimizedCopy(id, from: "second.mov", to: "third.mov")
        try store.archiveForRelink(id, from: "third.mov", restoring: "first.mov")
        XCTAssertEqual(store.transcript(id), latest)
        XCTAssertEqual(store.sourceStreams(id), [1])
        XCTAssertNil(store.confirmedMicrophones[id])

        let other = TranscriptStore(folder: folder)
        var correction = latest
        correction.speakers = ["Guest"]
        try other.save(correction)
        XCTAssertThrowsError(try store.useOptimizedCopy(id, from: "first.mov", to: "stale.mov"))
        XCTAssertEqual(TranscriptStore(folder: folder).transcript(id), correction)
    }

    func testOnlyVerifiedOptimizedCopiesOfOneMediaItemShareARecording() throws {
        let id = UUID()
        let store = TranscriptStore(folder: folder)
        try store.useOptimizedCopy(id, from: "host.mov", to: "first.mov")
        try store.useOptimizedCopy(id, from: "first.mov", to: "second.mov")
        let reopened = TranscriptStore(folder: folder)
        XCTAssertTrue(reopened.sameRecording(id: id, source: "host.mov", candidate: "second.mov"))
        XCTAssertTrue(reopened.sameRecording(id: id, source: "second.mov", candidate: "first.mov"))
        XCTAssertFalse(reopened.sameRecording(id: UUID(), source: "host.mov", candidate: "second.mov"))
        XCTAssertFalse(reopened.sameRecording(id: id, source: "host.mov", candidate: "host copy.mov"))
        XCTAssertFalse(reopened.sameRecording(id: id, source: "", candidate: "second.mov"))
        XCTAssertFalse(reopened.sameRecording(id: id, source: "", candidate: ""))
    }

    func testDamagedBackupCannotDisplaceActiveTranscript() throws {
        let store = TranscriptStore(folder: folder)
        let id = UUID()
        let first = Transcript(mediaID: id, locale: "en", words: [], speakers: ["Kai"])
        let second = Transcript(mediaID: id, locale: "en", words: [], speakers: ["Taylor"])
        try store.save(first)
        try store.archiveForRelink(id, from: "a.mov")
        try store.save(second)
        let backups = root.appendingPathComponent("Previous Transcripts")
        let url = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil).first)
        try Data("broken".utf8).write(to: url)
        XCTAssertThrowsError(try store.archiveForRelink(id, from: "b.mov", restoring: "a.mov"))
        XCTAssertEqual(store.transcript(id), second)
        XCTAssertEqual(TranscriptStore(folder: folder).transcript(id), second)
    }
}
