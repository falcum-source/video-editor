import AVFoundation
import EditorCore
import XCTest
@testable import Editor

final class CensorSourceTests: XCTestCase {
    @MainActor
    func testSamePathSwapCannotCommitStaleAudioCaptionsOrMouthTracking() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var p = try store.create(name: "Interview")
        let length = Time(seconds: 4)
        let camera = MediaItem(name: "Camera", kind: .video, fileName: "camera.mov", duration: length,
                               width: 640, height: 360, frameRate: .fps30)
        var mic = MediaItem(name: "Mic", kind: .audio, fileName: "mic.wav", duration: length, hasAudio: true)
        mic.audioStreams = [MediaAudioStream(index: 0, trackID: 11, name: "Mic")]
        p.media = [camera, mic]
        let picture = Clip(mediaID: camera.id, start: .zero, duration: length)
        let sound = Clip(mediaID: mic.id, start: .zero, duration: length)
        p.tracks = [Track(kind: .video, name: "V1", clips: [picture]), Track(kind: .audio, name: "A1", clips: [sound])]
        try p.link([picture.id, sound.id])
        let word = TranscriptWord(text: "secret", start: Time(seconds: 1), duration: Time(seconds: 0.5))
        let files = [mic.id: Transcript(mediaID: mic.id, locale: "en", words: [word])]
        let routes = [mic.id: [0]]
        let rules = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let hit = try XCTUnwrap(p.censorHits(files, cleanup: rules, sourceStreams: routes).first)
        let line = TimedCaption(text: hit.text, range: hit.range, words: Project.captionWords([hit]))
        _ = try p.addCaptions(timed: [line])
        try store.save(p)
        let model = EditorModel(project: p, store: store)
        defer { model.close() }
        try model.transcripts.saveDetected(files, streams: routes, chosen: [mic.id])
        let original = try ReviewedAudioFixture.install([11], for: mic, in: model, speech: true)
        defer { withExtendedLifetime(original) {} }
        _ = try ReviewedAudioFixture.install([], for: camera, in: model, speech: true)
        let reviewed = model.censorReviewRevisions()

        func apply(blur: Bool) async -> Bool {
            model.message = nil
            return await model.autoCensor([hit.id: .mute], cleanup: rules, pitch: 880, level: 0.2, blur: blur,
                                          custom: [:], removing: [], reviewed: p, reviewedFiles: files,
                                          sourceStreams: routes, reviewedRevisions: reviewed)
        }

        // A separate camera is relevant only when producing a mouth mask.
        try Data([4, 5, 6]).write(to: model.library.url(camera), options: .atomic)
        let staleCamera = await apply(blur: true)
        XCTAssertFalse(staleCamera)
        XCTAssertTrue(model.message?.contains("recording changed") == true)
        XCTAssertEqual(model.project, p)
        let audioOnly = await apply(blur: false)
        guard audioOnly else { return XCTFail(model.message ?? "Unchanged microphone rejected") }
        XCTAssertEqual(model.project.captionTracks.first?.clips.first?.title?.text, "s*****")
        model.undo()
        XCTAssertEqual(model.project, p)

        // Neither a stale cached asset nor reopening with identical microphone
        // IDs should allow a review of the old file to edit the replacement.
        try Data([7, 8, 9]).write(to: model.library.url(mic), options: .atomic)
        let staleAudio = await apply(blur: false)
        XCTAssertFalse(staleAudio)
        XCTAssertEqual(model.project, p)
        let reopened = try ReviewedAudioFixture.install([11], for: mic, in: model, speech: true)
        defer { withExtendedLifetime(reopened) {} }
        XCTAssertNotNil(model.library.reviewedAudio(mic, streams: [0]))
        let staleReview = await apply(blur: false)
        XCTAssertFalse(staleReview)
        XCTAssertEqual(model.project, p)
    }
}
