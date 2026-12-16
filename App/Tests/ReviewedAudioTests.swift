import AVFoundation
import EditorCore
import XCTest
@testable import Editor

/// Use actual AVAssetTrack IDs without asking for speech access or decoding audio.
enum ReviewedAudioFixture {
    @MainActor static func install(_ ids: [CMPersistentTrackID], for item: MediaItem,
                                   in model: EditorModel, speech: Bool = false) throws -> AVMutableComposition {
        let composition = AVMutableComposition()
        var tracks: [AVAssetTrack] = []
        for id in ids {
            let track = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: id))
            XCTAssertEqual(track.trackID, id)
            tracks.append(track)
        }
        let asset = AVURLAsset(url: model.library.url(item))
        // Exercise the file-revision check independently of AVAssetTrack order.
        var identity: MediaFileIdentity?
        if speech {
            if !FileManager.default.fileExists(atPath: asset.url.path) {
                try FileManager.default.createDirectory(at: asset.url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data([1, 2, 3]).write(to: asset.url)
            }
            identity = try XCTUnwrap(MediaFileIdentity.readOnWorker(asset.url))
        }
        let entry = MediaLibrary.Loaded(asset: asset, video: nil, audio: tracks.first, naturalSize: .zero,
                                        preferredTransform: .identity, length: item.duration, audioTracks: tracks, fileIdentity: identity)
        model.library.install(entry, for: item.id)
        return composition
    }
}

final class ReviewedAudioTests: XCTestCase {
    @MainActor
    func testSamePathReorderRejectsPendingSpeechAndCensorWithoutAffectingEitherTrack() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var project = try store.create(name: "Live")
        var item = MediaItem(name: "Recording", kind: .audio, fileName: "take.mov",
                             duration: Time(seconds: 12), hasAudio: true)
        item.audioStreams = [MediaAudioStream(index: 0, trackID: 11, name: "Game"),
                             MediaAudioStream(index: 1, trackID: 22, name: "Mic")]
        project.media = [item]
        try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero, streams: .merged)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        let first = TranscriptWord(text: "Hello", start: .zero, duration: Time(seconds: 0.5))
        let word = TranscriptWord(text: "secret", start: Time(seconds: 6), duration: Time(seconds: 0.5))
        let saved = Transcript(mediaID: item.id, locale: "en", words: [first, word])
        let files = [item.id: saved]
        let routes = [item.id: [1]]
        try model.transcripts.saveDetected(files, streams: routes, chosen: [item.id])
        let original = try ReviewedAudioFixture.install([11, 22], for: item, in: model, speech: true)
        defer { withExtendedLifetime(original) {} }
        XCTAssertNotNil(model.library.reviewedAudio(item, streams: [1]))
        let request = model.transcriptRequest(source: item.id, locale: Locale(identifier: "en"))
        let replacement = TranscriptReplacement(request: request,
                                                 result: Transcript(mediaID: item.id, locale: "en", words: [first]),
                                                 streams: [1], missed: word.start, run: model.transcriptProgress.run)
        let reordered = try ReviewedAudioFixture.install([22, 11], for: item, in: model, speech: true)
        defer { withExtendedLifetime(reordered) {} }
        XCTAssertNil(model.library.reviewedAudio(item, streams: request.savedStreams(item.id)))
        XCTAssertNil(model.library.reviewedAudio(item, streams: item.likelyVoiceStreams))
        await model.acceptTranscriptReplacement(replacement)
        XCTAssertEqual(model.transcripts.transcript(item.id), saved)
        let rules = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let hit = try XCTUnwrap(project.censorHits(files, cleanup: rules, sourceStreams: routes).first)
        for sound in [WordCensor.Sound.bleep, .mute, .reverse, .custom] {
            model.message = nil
            let changed = await model.autoCensor([hit.id: sound], cleanup: rules, pitch: 880, level: 0.35,
                                                 blur: false, custom: [hit.id: item.id], removing: [],
                                                 reviewed: project, reviewedFiles: files, sourceStreams: routes)
            XCTAssertFalse(changed)
            XCTAssertEqual(model.message, SpeakerMicrophones.Failure.changed.errorDescription)
            XCTAssertEqual(model.project, project)
        }
        XCTAssertEqual(model.transcripts.confirmedMicrophones, routes)
    }
}
