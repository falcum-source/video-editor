import EditorCore
import XCTest
@testable import Editor

final class QuietTranscriptReviewTests: XCTestCase {
    @MainActor
    func testCachedMultistreamReviewSurvivesCancellationAndRejectsChangedMicrophones() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var project = try store.create(name: "Interview")
        var file = MediaItem(name: "Round table", kind: .audio, fileName: "voices.mov",
                             duration: Time(seconds: 56), hasAudio: true)
        file.audioStreams = [MediaAudioStream(index: 0, trackID: 1, name: "Mix"),
                             MediaAudioStream(index: 1, trackID: 2, name: "Host"),
                             MediaAudioStream(index: 2, trackID: 3, name: "Guest")]
        project.media = [file]
        try project.insert(media: file.id, inTrack: project.audioTracks[0].id, at: .zero)
        try store.save(project)
        let id = file.id
        let said = ["How", "was", "the", "climb?", "Cold", "but", "beautiful."]
        let words = (0..<110).map { index in
            TranscriptWord(text: said[index % said.count], start: Time(seconds: Double(index) * 0.5),
                           duration: Time(seconds: 0.4), speaker: index % 7 < 4 ? 0 : 1)
        }
        let cached = Transcript(mediaID: id, locale: "en-US", words: words, speakers: ["Lee", "Kai"])
        let result = Transcript(mediaID: id, locale: cached.locale, words: words.filter {
            $0.start < Time(seconds: 10) || $0.start >= Time(seconds: 20)
        })
        let folder = store.folder(project.id).appendingPathComponent("Transcripts", isDirectory: true)
        try TranscriptStore(folder: folder).saveDetected([id: cached], streams: [id: [1, 2]], chosen: [id])
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        let tracks = try ReviewedAudioFixture.install([1, 2, 3], for: file, in: model)
        defer { withExtendedLifetime(tracks) {} }

        @MainActor func prompt() throws -> TranscriptReplacement {
            let request = model.transcriptRequest(source: id, locale: Locale(identifier: cached.locale))
            let missed = try XCTUnwrap(request.quietLoss(in: result))
            // The word at 10.0 still falls inside the recognition jitter allowance.
            XCTAssertEqual(missed, Time(seconds: 10.5))
            return TranscriptReplacement(request: request, result: result, streams: request.savedStreams(id),
                                         missed: missed, run: model.transcriptProgress.run)
        }
        func assertUnchanged(_ route: [Int]) {
            let reopened = TranscriptStore(folder: folder)
            XCTAssertEqual(reopened.transcript(id), cached)
            XCTAssertEqual(reopened.confirmedMicrophones[id], route)
        }

        let cancelled = try prompt()
        cancelled.discard()
        model.acceptTranscriptReplacement(cancelled)
        assertUnchanged([1, 2])

        let stale = try prompt()
        XCTAssertTrue(model.transcriptProgress.begin())
        model.transcriptProgress.end()
        model.acceptTranscriptReplacement(stale)
        assertUnchanged([1, 2])

        XCTAssertTrue(model.transcriptProgress.begin())
        let interrupted = try prompt()
        model.cancelTranscription()
        model.transcriptProgress.end()
        model.acceptTranscriptReplacement(interrupted)
        assertUnchanged([1, 2])

        XCTAssertTrue(model.transcriptProgress.begin())
        model.transcriptProgress.end()
        let sameWindow = try prompt()
        try model.transcripts.saveDetected([id: cached], streams: [id: [2]], chosen: [id])
        model.acceptTranscriptReplacement(sameWindow)
        assertUnchanged([2])

        let otherWindow = try prompt()
        try TranscriptStore(folder: folder).saveDetected([id: cached], streams: [id: [1]], chosen: [id])
        model.acceptTranscriptReplacement(otherWindow)
        assertUnchanged([1])

        // A fresh review from the changed route may replace the file once.
        let fresh = EditorModel(project: project, store: store)
        defer { fresh.close() }
        let reopenedTracks = try ReviewedAudioFixture.install([1, 2, 3], for: file, in: fresh)
        defer { withExtendedLifetime(reopenedTracks) {} }
        let request = fresh.transcriptRequest(source: id, locale: Locale(identifier: cached.locale))
        let accepted = TranscriptReplacement(request: request, result: result, streams: request.savedStreams(id),
                                             missed: try XCTUnwrap(request.quietLoss(in: result)),
                                             run: fresh.transcriptProgress.run)
        fresh.acceptTranscriptReplacement(accepted)
        XCTAssertFalse(accepted.claim(currentRun: fresh.transcriptProgress.run))
        let saved = TranscriptStore(folder: folder)
        XCTAssertEqual(saved.transcript(id), result)
        XCTAssertEqual(saved.confirmedMicrophones[id], [1])
    }
}
