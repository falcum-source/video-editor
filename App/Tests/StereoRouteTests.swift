import EditorCore
import XCTest
@testable import Editor

final class StereoRouteTests: XCTestCase {
    private var recording: MediaItem {
        var item = MediaItem(name: "Interview", kind: .audio, fileName: "panel.mov",
                             duration: Time(seconds: 6), hasAudio: true)
        // Neither side number (0 or 1) identifies the actual interview track (2).
        item.audioStreams = [
            MediaAudioStream(index: 0, trackID: 11, channels: 2, name: "Music"),
            MediaAudioStream(index: 1, trackID: 22, channels: 1, name: "Backup mic"),
            MediaAudioStream(index: 2, trackID: 33, channels: 2, name: "Interview")
        ]
        return item
    }

    @MainActor
    func testTwoSpeakerLabelsRetainOnePhysicalTrackForRecognitionAndCensoring() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let item = recording
        let id = item.id
        var project = Project(name: "Panel")
        project.media = [item]
        let sound = try project.insert(media: id, inTrack: project.audioTracks[0].id, at: .zero, streams: .merged)
        let words = [
            TranscriptWord(text: "secret", start: Time(seconds: 1), duration: Time(seconds: 0.4), speaker: 0),
            TranscriptWord(text: "secret", start: Time(seconds: 3), duration: Time(seconds: 0.4), speaker: 1)
        ]
        let heard = Transcript(mediaID: id, locale: "en", words: words, speakers: ["Speaker 1", "Speaker 2"])
        let route = try SpeakerMicrophones.resolve(item, trackIDs: [11, 22, 33], selection: [2],
                                                   hasTranscript: false, saved: nil)
        XCTAssertEqual(SplitStereo.stream(item, streams: Set(route), trackIDs: [11, 22, 33]), 2)
        let store = TranscriptStore(folder: folder, media: [item])
        let notice = try await EditorModel.publishSpeakerDetection([id: heard], hasSpeaker: true,
            timelineMedia: [id], inputs: [id], streams: [id: route], chosen: [id], to: store)
        XCTAssertNil(notice)
        let reopened = TranscriptStore(folder: folder, media: [item])
        XCTAssertEqual(reopened.confirmedMicrophones, [id: [2]])
        let request = TranscriptRequest(source: id, locale: Locale(identifier: "en"), localOnly: false,
                                        project: project, files: reopened.all, streams: reopened.sourceStreams)
        XCTAssertTrue(request.requiresDevice(id, currentPreference: false))
        XCTAssertEqual(request.savedStreams(id), [2])
        XCTAssertThrowsError(try SpeakerMicrophones.resolve(item, trackIDs: [33, 22, 11], selection: nil,
                                                            hasTranscript: true, saved: request.savedStreams(id)))
        let rules = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        for layout in [AudioStreamLayout.merged, .separate] {
            var edit = project
            if layout == .separate { _ = try edit.separateAudioStreams(sound.id) }
            let routes = reopened.confirmedMicrophones
            let hits = edit.censorHits(reopened.all, cleanup: rules, sourceStreams: routes)
            XCTAssertEqual(hits.count, 2)
            let choices = Dictionary(uniqueKeysWithValues: hits.map { ($0.id, WordCensor.Sound.bleep) })
            try edit.autoCensor(reopened.all, choices: choices, cleanup: rules, pitch: 880, level: 0.4, sourceStreams: routes)
            let edits = edit.audioTracks.flatMap(\.clips).flatMap { $0.censors ?? [] }
            XCTAssertEqual(edits.map(\.stream), [2, 2])
        }
    }

    @MainActor
    func testAutomaticStereoRouteCanIdentifySpeakersWithoutGrantingCensorConsent() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var item = recording
        item.audioStreams?[1].name = "Ambience"
        item.audioStreams?[2].name = "Studio mics"
        let id = item.id
        let route = try SpeakerMicrophones.resolve(item, trackIDs: [11, 22, 33], selection: nil,
                                                   hasTranscript: false, saved: nil)
        XCTAssertEqual(SplitStereo.stream(item, streams: Set(route), trackIDs: [11, 22, 33]), 2)
        let word = TranscriptWord(text: "Hello", start: .zero, duration: Time(seconds: 1), speaker: 0)
        let heard = Transcript(mediaID: id, locale: "en", words: [word], speakers: ["Speaker 1"])
        let store = TranscriptStore(folder: folder, media: [item])
        let notice = try await EditorModel.publishSpeakerDetection([id: heard], hasSpeaker: true,
            timelineMedia: [id], inputs: [id], streams: [id: route], to: store)
        XCTAssertNil(notice)
        let reopened = TranscriptStore(folder: folder, media: [item])
        XCTAssertEqual(reopened.sourceStreams(id), [2])
        XCTAssertNil(reopened.confirmedMicrophones[id])
    }

    @MainActor
    func testLabellingSavedStereoDoesNotGrantCensorConsentOrRebindLegacyWords() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let item = recording
        let id = item.id
        for route: [Int]? in [nil, [2]] {
            let path = folder.appendingPathComponent(UUID().uuidString)
            let store = TranscriptStore(folder: path, media: [item])
            let word = TranscriptWord(text: "Corrected", start: .zero, duration: Time(seconds: 1))
            var saved = Transcript(mediaID: id, locale: "en", words: [word])
            try store.save(saved, streams: route)
            saved.words[0].speaker = 0
            saved.speakers = ["Speaker 1"]
            let notice = try await EditorModel.publishSpeakerDetection([id: saved], hasSpeaker: true,
                timelineMedia: [id], inputs: [id], streams: [id: [2]], to: store)
            XCTAssertNil(notice)
            let reopened = TranscriptStore(folder: path, media: [item])
            XCTAssertEqual(reopened.transcript(id), saved)
            XCTAssertEqual(reopened.sourceStreams(id), route)
            XCTAssertNil(reopened.confirmedMicrophones[id])
        }
    }
}
