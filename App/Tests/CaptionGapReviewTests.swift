import EditorCore
import XCTest
@testable import Editor

final class CaptionGapReviewTests: XCTestCase {
    @MainActor
    func testReviewSurvivesNavigationCancellationAndDuplicateButExpiresOnEditOrSequenceSwitch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var project = try store.create(name: "Voice")
        let file = MediaItem(name: "Take", kind: .audio, fileName: "voice.wav", duration: Time(seconds: 9), hasAudio: true)
        project.media = [file]
        try project.insert(media: file.id, inTrack: project.audioTracks[0].id, at: .zero)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        let word = TranscriptWord(text: "Corrected.", start: Time(seconds: 8), duration: Time(seconds: 0.5))
        let transcript = Transcript(mediaID: file.id, locale: "en", words: [word])
        try model.transcripts.save(transcript)
        XCTAssertTrue(model.captionsFromTranscript())
        let before = model.project
        let progress = model.captionProgress
        let gap = TimeRange(start: Time(seconds: 2), end: Time(seconds: 4))
        progress.rememberGaps([gap], in: model)
        model.select(before.captionTracks.first?.clips.first?.id)
        XCTAssertTrue(progress.begin())
        progress.cancel()
        progress.end()
        XCTAssertFalse(model.captionsFromTranscript())
        XCTAssertTrue(model.message?.contains("already exist") == true)
        XCTAssertEqual(progress.reviewGaps, [gap])
        XCTAssertEqual(model.project, before)
        XCTAssertEqual(model.transcript(of: file.id), transcript)
        model.undo()
        XCTAssertTrue(progress.reviewGaps.isEmpty)
        model.redo()
        XCTAssertTrue(progress.reviewGaps.isEmpty)
        progress.rememberGaps([gap], in: model)
        model.timelinePath = [UUID()]
        XCTAssertTrue(progress.reviewGaps.isEmpty)
        model.timelinePath = []
    }
}
