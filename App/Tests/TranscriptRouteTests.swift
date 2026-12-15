import EditorCore
import XCTest
@testable import Editor

final class TranscriptRouteTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    func testOldReaderAndCorrectionRoundTrip() throws {
        let id = UUID()
        var t = Transcript(mediaID: id, locale: "en", words: [])
        let store = TranscriptStore(folder: folder)
        try store.saveDetected([id: t], streams: [id: [2, 0]])
        let data = try Data(contentsOf: folder.appendingPathComponent(id.uuidString + ".json"))
        XCTAssertEqual(Transcript.decode(data), t)
        t.speakers = ["Guest"]
        try store.save(t)
        let reopened = TranscriptStore(folder: folder)
        XCTAssertEqual(reopened.sourceStreams(id), [0, 2])
        XCTAssertEqual(reopened.transcript(id), t)
        try reopened.archiveForRelink(id)
        XCTAssertNil(reopened.sourceStreams(id))
    }

    func testLegacyAndConcurrentRouteChanges() throws {
        let id = UUID()
        let t = Transcript(mediaID: id, locale: "en", words: [])
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try t.encoded().write(to: folder.appendingPathComponent(id.uuidString + ".json"))
        let old = TranscriptStore(folder: folder)
        XCTAssertEqual(old.transcript(id), t)
        XCTAssertNil(old.sourceStreams(id))
        try TranscriptStore(folder: folder).save(t, streams: [1])
        XCTAssertThrowsError(try old.saveDetected([id: t]))
        XCTAssertEqual(TranscriptStore(folder: folder).sourceStreams(id), [1])
    }

    func testRejectsInvalidOrMismatchedRoutesBeforePublication() throws {
        let id = UUID()
        let t = Transcript(mediaID: id, locale: "en", words: [])
        let store = TranscriptStore(folder: folder)
        for route in [[], [0, 0], [-1]] {
            XCTAssertThrowsError(try store.saveDetected([id: t], streams: [id: route]))
        }
        XCTAssertThrowsError(try store.saveDetected([UUID(): t]))
        XCTAssertTrue(store.all.isEmpty)
        XCTAssertTrue(TranscriptStore(folder: folder).all.isEmpty)
    }

    func testOnlyExplicitMicrophonesCanOverrideCensorRouting() throws {
        let a = UUID(), b = UUID()
        let files = [a: Transcript(mediaID: a, locale: "en", words: []),
                     b: Transcript(mediaID: b, locale: "en", words: [])]
        let store = TranscriptStore(folder: folder)
        try store.saveDetected(files, streams: [a: [1], b: [0, 1]], chosen: [a])
        try store.saveDetected(files)
        let reopened = TranscriptStore(folder: folder)
        XCTAssertEqual(reopened.confirmedMicrophones, [a: [1]])
        try reopened.save(try XCTUnwrap(files[a]), streams: [0])
        XCTAssertTrue(reopened.confirmedMicrophones.isEmpty)
        XCTAssertThrowsError(try store.saveDetected(files))
    }
}
