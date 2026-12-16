import EditorCore
import XCTest
@testable import Editor

final class SubtitlePreviewTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func fixture() throws -> (SubtitlePreview.Request, Transcript) {
        var project = Project(name: "Meeting")
        let length = Time(seconds: 3)
        let item = MediaItem(name: "Meeting", kind: .audio, fileName: "talk.m4a", duration: length, hasAudio: true)
        project.media = [item]
        _ = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero)
        let words = [TranscriptWord(text: "Hello", start: .zero, duration: Time(seconds: 0.4), speaker: 0),
                     TranscriptWord(text: "Hi", start: Time(seconds: 2), duration: Time(seconds: 0.4), speaker: 1)]
        let file = Transcript(mediaID: item.id, locale: "en", words: words, speakers: ["Alice", "Bert"])
        let store = TranscriptStore(folder: folder.appendingPathComponent("Transcripts"), media: project.media)
        try store.save(file, streams: [1])
        let timed = Project.captionWords(CaptionTranscript.words(project, files: store.all))
        let track = try project.addCaptions(timed: Project.timedCaptionLines(timed, frameRate: project.settings.frameRate))
        let request = SubtitlePreview.Request(project: project, folder: folder, sources: store.captionSources,
                                              format: .webVTT, track: track, keepStyling: false,
                                              range: .whole, speakerVoices: true)
        return (request, file)
    }

    func testReplacementAfterRenderPreservesOnlyReviewedAliases() async throws {
        let (request, transcript) = try fixture()
        let id = try XCTUnwrap(request.track)
        try DialogueSpeakerNames(folder: folder, sequence: nil, track: id).replacing(1, with: "Guest")
        let result = try await request.prepare()
        XCTAssertTrue(result.text.contains("<v Alice>"))
        XCTAssertTrue(result.text.contains("<v Guest>"))
        XCTAssertEqual(result.checkedText(), result.text)
        let other = TranscriptStore(folder: request.sources.folder)
        var changed = transcript
        changed.speakers[0] = "Carol"
        try other.save(changed)
        let reviewed = result.checked()
        XCTAssertTrue(reviewed.text.contains("<v Speaker 1>"))
        XCTAssertTrue(reviewed.text.contains("<v Guest>"))
        XCTAssertFalse(reviewed.text.contains("Carol"))
        let late = try await request.prepare()
        XCTAssertEqual(late.checkedText(), reviewed.text)
        try DialogueSpeakerNames(folder: folder, sequence: nil, track: id).replacing(1, with: "")
        let anonymous = reviewed.checked()
        XCTAssertTrue(anonymous.text.contains("<v Speaker 2>"))
        try DialogueSpeakerNames(folder: folder, sequence: nil, track: id).replacing(1, with: "Guest")
        XCTAssertEqual(anonymous.checkedText(), anonymous.text)
    }

    func testRouteOnlyChangeAndCancellationCannotPublishOldNames() async throws {
        let (request, transcript) = try fixture()
        let result = try await request.prepare()
        XCTAssertEqual(result.checkedText(), result.text)
        let other = TranscriptStore(folder: request.sources.folder)
        try other.save(transcript, streams: [0])
        XCTAssertFalse(result.checkedText().contains("Alice"))
        XCTAssertFalse(result.checkedText().contains("Bert"))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await request.prepare()
        }
        do {
            _ = try await task.value
            XCTFail("A cancelled preview must not publish content")
        } catch is CancellationError {}
    }

    func testAliasBoundaryAndAtomicInvalidation() async throws {
        let (request, _) = try fixture()
        let track = try XCTUnwrap(request.track)
        let aliases = try DialogueSpeakerNames(folder: folder, sequence: nil, track: track)
        try aliases.replacing(63, with: "Last")
        let saved = try DialogueSpeakerNames(folder: folder, sequence: nil, track: track)
        XCTAssertEqual(saved.values[63], "Last")
        XCTAssertThrowsError(try saved.replacing(64, with: "Overflow"))
        XCTAssertThrowsError(try aliases.replacing(0, with: "Stale"))
        let preview = try await request.prepare()
        XCTAssertTrue(preview.text.contains("<v Alice>"))
        try JSONEncoder().encode([64: "Overflow"]).write(to: saved.file, options: .atomic)
        XCTAssertTrue(preview.checkedText().contains("<v Speaker 1>"))
        let invalid = try await request.prepare()
        XCTAssertEqual(invalid.checkedText(), preview.checkedText())
        XCTAssertFalse(invalid.checkedText().contains("Overflow"))
    }
}
