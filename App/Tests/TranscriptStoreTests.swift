import EditorCore
import XCTest
@testable import Editor

final class TranscriptStoreTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let id = UUID()
    private var file: URL { folder.appendingPathComponent(id.uuidString + ".json") }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func transcript(_ id: UUID, text: String = "Hello", speaker: Int? = nil) -> Transcript {
        let word = TranscriptWord(text: text, start: .zero, duration: Time(seconds: 1), speaker: speaker)
        return Transcript(mediaID: id, locale: "en", words: [word])
    }

    func testOnlyMatchingUUIDSidecarCanSetTheActiveMicrophone() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let backup = try StoredTranscript(transcript(id, text: "Private"), streams: [1], confirmed: true)
        for path in ["backup.json", UUID().uuidString + ".json"] {
            try backup.encoded().write(to: folder.appendingPathComponent(path))
        }
        let none = TranscriptStore(folder: folder)
        XCTAssertTrue(none.all.isEmpty)
        XCTAssertNil(none.confirmedMicrophones[id])
        let active = try StoredTranscript(transcript(id), streams: [0], confirmed: true)
        let alternate = folder.appendingPathComponent(id.uuidString.lowercased() + ".json")
        try active.encoded().write(to: alternate)
        let loaded = TranscriptStore(folder: folder)
        XCTAssertEqual(loaded.transcript(id), active.value)
        XCTAssertEqual(loaded.confirmedMicrophones[id], [0])
        let corrected = transcript(id, text: "Correction")
        try loaded.save(corrected)
        let reopened = TranscriptStore(folder: folder)
        XCTAssertEqual(reopened.transcript(id), corrected)
        XCTAssertEqual(reopened.confirmedMicrophones[id], [0])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 3)
    }

    func testAnotherWindowInvalidatesRemovalAndRetranscription() throws {
        let reading = TranscriptStore(folder: folder)
        try reading.save(transcript(id))
        try reading.checkCurrent([id])
        let corrected = transcript(id, text: "A correction")
        try TranscriptStore(folder: folder).save(corrected)
        XCTAssertThrowsError(try reading.checkCurrent([id]))
        XCTAssertThrowsError(try reading.save(transcript(id, text: "Stale edit")))
        XCTAssertEqual(TranscriptStore(folder: folder).all[id], corrected)
    }

    func testOtherWindowCorrectionRejectsEntireBatch() throws {
        let scanning = TranscriptStore(folder: folder)
        try scanning.save(transcript(id))
        let other = TranscriptStore(folder: folder)
        let correction = transcript(id, text: "Goodbye")
        try other.save(correction)
        let newID = UUID()
        XCTAssertThrowsError(try scanning.saveDetected([id: transcript(id, speaker: 1), newID: transcript(newID)]))
        XCTAssertEqual(scanning.all, [id: transcript(id)])
        XCTAssertEqual(TranscriptStore(folder: folder).all, [id: correction])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [file.lastPathComponent])
    }

    func testNewTranscriptCannotReplaceOneCreatedByAnotherWindow() throws {
        let scanning = TranscriptStore(folder: folder)
        let other = TranscriptStore(folder: folder)
        let created = transcript(id, speaker: 2)
        try other.saveDetected([id: created])
        XCTAssertThrowsError(try scanning.saveDetected([id: transcript(id, speaker: 1)]))
        XCTAssertTrue(scanning.all.isEmpty)
        XCTAssertEqual(TranscriptStore(folder: folder).all, [id: created])
    }

    func testRemovedTranscriptStaysRemoved() throws {
        let scanning = TranscriptStore(folder: folder)
        try scanning.save(transcript(id))
        TranscriptStore(folder: folder).remove(id)
        XCTAssertThrowsError(try scanning.saveDetected([id: transcript(id, speaker: 1)]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testMalformedAndUnreadableFilesAreNotMissing() throws {
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let broken = Data("{".utf8)
        try broken.write(to: file)
        let store = TranscriptStore(folder: folder)
        XCTAssertThrowsError(try store.saveDetected([id: transcript(id)]))
        XCTAssertEqual(try Data(contentsOf: file), broken)
        try files.removeItem(at: file)
        try files.createDirectory(at: file, withIntermediateDirectories: false)
        XCTAssertThrowsError(try store.saveDetected([id: transcript(id)]))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: file.path), [])
    }

    func testArchiveExcludesBothBackupsAndUnpublishedTranscripts() {
        let staged = "Transcripts/.speakers-\(UUID().uuidString)/\(id.uuidString)"
        XCTAssertFalse(ProjectArchive.includes(staged))
        XCTAssertFalse(ProjectArchive.includes(staged + ".json"))
        XCTAssertTrue(ProjectArchive.includes("Transcripts/" + file.lastPathComponent))
    }
}
