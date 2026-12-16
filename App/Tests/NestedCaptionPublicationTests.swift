import EditorCore
import XCTest
@testable import Editor

final class NestedCaptionPublicationTests: XCTestCase {
    @MainActor
    func testOnlyReviewedLocalSpeechCanPublishThenUndoInTheParent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var project = try store.create(name: "Take")
        let receipt = SpeakerReviewReceipt.directory(store.folder(project.id))
        defer { try? FileManager.default.removeItem(at: receipt) }
        let source = root.appendingPathComponent("voice.m4a")
        try SampleMedia.makeTone(at: source, seconds: 2)
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let item = try await library.importFile(at: source)
        project.media.append(item)
        let clip = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero)
        _ = try project.nest(clipIDs: [clip.id])
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        await model.open()
        let recorded = Transcript(mediaID: item.id, locale: "en", words: [
            TranscriptWord(text: "Corrected", start: Time(seconds: 0.3), duration: Time(seconds: 0.4), speaker: 1)
        ])
        try model.transcripts.saveDetected([item.id: recorded], streams: [item.id: [0]], inferred: true)
        let before = model.project
        let unconfirmed = await model.generateTranscriptCaptions(style: CaptionStyle(), nested: true)
        XCTAssertFalse(unconfirmed)
        XCTAssertEqual(model.project, before)
        _ = try XCTUnwrap(model.transcripts.confirmSpeaker(1, in: item.id, words: [0]))
        let ordinary = await model.generateTranscriptCaptions(style: CaptionStyle())
        XCTAssertFalse(ordinary)
        let approved = await model.generateTranscriptCaptions(style: CaptionStyle(), nested: true)
        XCTAssertTrue(approved, model.message ?? "")
        XCTAssertEqual(model.project.captionTracks.first?.clips.first?.title?.words.first?.speaker, 1)
        XCTAssertEqual(model.project.nested, before.nested)
        model.undo()
        XCTAssertEqual(model.project, before)
        try Data(contentsOf: source).write(to: library.url(item), options: .atomic)
        let stale = await model.generateTranscriptCaptions(style: CaptionStyle(), nested: true)
        XCTAssertFalse(stale)
        XCTAssertEqual(model.project, before)
    }
}
