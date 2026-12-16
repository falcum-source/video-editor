import EditorCore
import XCTest
@testable import Editor

final class NestedCaptionSourceTests: XCTestCase {
    func testReviewCannotMoveAcrossMicrophonesMissingFilesOrSameNameReplacements() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: SpeakerReviewReceipt.directory(root))
            try? FileManager.default.removeItem(at: root)
        }
        let folder = root.appendingPathComponent("Transcripts")
        let media = root.appendingPathComponent("Media")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let source = media.appendingPathComponent("mic.mov")
        let bytes = Data([21, 5, 12])
        try bytes.write(to: source)
        let item = MediaItem(name: "Voice", kind: .audio, fileName: source.lastPathComponent,
                             duration: Time(seconds: 3), hasAudio: true)
        let id = item.id
        let word = TranscriptWord(text: "Corrected", start: .zero, duration: Time(seconds: 1), speaker: 0)
        let file = Transcript(mediaID: id, locale: "en", words: [word])
        let store = TranscriptStore(folder: folder, media: [item])
        try store.saveDetected([id: file], streams: [id: [1]], chosen: [id], inferred: true)
        let stamp = try XCTUnwrap(MediaFileIdentity.readOnWorker(source))
        XCTAssertFalse(store.reviewedNestedSource(id, url: source, revision: stamp, route: [1]))
        _ = try XCTUnwrap(store.confirmSpeaker(0, in: id, words: [0]))
        let prepared = try await TranscriptStore.prepare(folder: folder)
        let loaded = TranscriptStore(folder: folder, media: [item], prepared: prepared)
        try await loaded.checkForAudition(id)
        XCTAssertTrue(loaded.reviewedNestedSource(id, url: source, revision: stamp, route: [1]))
        XCTAssertFalse(loaded.reviewedNestedSource(id, url: source, revision: stamp, route: [0]))
        try bytes.write(to: source, options: .atomic)
        let newStamp = try XCTUnwrap(MediaFileIdentity.readOnWorker(source))
        XCTAssertNotEqual(newStamp, stamp)
        XCTAssertThrowsError(try loaded.checkCurrent([id]))
        for reopening in [TranscriptStore(folder: folder, media: [item], prepared: prepared),
                          TranscriptStore(folder: folder, media: [item])] {
            XCTAssertEqual(reopening.transcript(id), file)
            XCTAssertFalse(reopening.reviewedNestedSource(id, url: source, revision: newStamp, route: [1]))
        }
        try FileManager.default.removeItem(at: source)
        let offline = TranscriptStore(folder: folder, media: [item])
        XCTAssertFalse(offline.reviewedNestedSource(id, url: source, revision: newStamp, route: [1]))
    }
}
