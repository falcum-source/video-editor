import EditorCore
import XCTest
@testable import Editor

final class CensorPreviewWarningTests: XCTestCase {
    @MainActor
    func testOpeningWarnsOnceForReorderedCensoredAudioOnly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var project = try store.create(name: "Interview")
        var item = MediaItem(name: "Guest", kind: .audio, fileName: "guest.mov",
                             duration: Time(seconds: 2), hasAudio: true)
        item.audioStreams = [MediaAudioStream(index: 0, trackID: 11, name: "Game"),
                             MediaAudioStream(index: 1, trackID: 22, name: "Mic")]
        project.media = [item]
        try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero, streams: .merged)
        let clean = project
        let word = TranscriptWord(text: "secret", start: .zero, duration: Time(seconds: 0.5))
        let files = [item.id: Transcript(mediaID: item.id, locale: "en", words: [word])]
        let rules = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let hit = try XCTUnwrap(project.censorHits(files, cleanup: rules).first)
        try project.autoCensor(files, choices: [hit.id: .bleep], cleanup: rules, pitch: 880, level: 0.35)

        @MainActor func warning(_ edit: Project, _ tracks: [Int32], existing: String? = nil) async throws -> String? {
            try store.save(edit)
            let model = EditorModel(project: edit, store: store)
            defer {
                model.close()
                model.versionKeeper.flush()
                store.thumbnailer.cancel(edit.id)
            }
            // Opening revalidates the file revision before checking track IDs.
            // Use a backed fixture so this exercises reordered tracks, not offline media.
            let fixture = try ReviewedAudioFixture.install(tracks, for: item, in: model, speech: true)
            let installed = try XCTUnwrap(model.library.entry(item.id)?.loadID)
            defer { withExtendedLifetime(fixture) {} }
            model.message = existing
            await model.open()
            XCTAssertEqual(model.library.entry(item.id)?.loadID, installed)
            let message = model.message
            model.message = nil
            model.reloadPreview()
            await model.open()
            XCTAssertNil(model.message)
            return message
        }

        let reordered = try await warning(project, [22, 11])
        let text = try XCTUnwrap(reordered)
        XCTAssertTrue(text.contains(item.name))
        XCTAssertTrue(text.contains("muted"))
        XCTAssertTrue(text.contains("Restore the original"))
        let matching = try await warning(project, [11, 22])
        XCTAssertNil(matching)
        let unprotected = try await warning(clean, [22, 11])
        XCTAssertNil(unprotected)
        let existing = try await warning(project, [22, 11], existing: "Keep this warning")
        XCTAssertEqual(existing, "Keep this warning")
    }
}
