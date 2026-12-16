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
