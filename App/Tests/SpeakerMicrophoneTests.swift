import EditorCore
import XCTest
@testable import Editor

final class SpeakerMicrophoneTests: XCTestCase {
    private var recording: MediaItem {
        var item = MediaItem(name: "Interview", kind: .audio, fileName: "Interview.mov",
                             duration: Time(seconds: 4), hasAudio: true)
        item.audioStreams = [
            MediaAudioStream(index: 0, trackID: 8, channels: 2, name: "Game"),
            MediaAudioStream(index: 1, trackID: 9, channels: 1, name: "Mic"),
            MediaAudioStream(index: 2, trackID: 10, channels: 1)
        ]
        return item
    }

    func testUnnamedMonoCanJoinOrReplaceNamedMicAcrossLayouts() throws {
        let item = recording
        var project = Project(name: "Interview")
        project.media.append(item)
        let sound = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero, streams: .merged)
        for layout in [AudioStreamLayout.merged, .separate] {
            if layout == .separate { _ = try project.separateAudioStreams(sound.id) }
            XCTAssertEqual(project.untranscribedMedia([:]), [item.id])
            let media = try XCTUnwrap(project.mediaItem(item.id))
            func resolve(_ selection: Set<Int>?) throws -> [Int] {
                try SpeakerMicrophones.resolve(media, trackIDs: [8, 9, 10], selection: selection,
                                               hasTranscript: false, saved: nil)
            }
            XCTAssertEqual(try resolve(nil), [1])
            XCTAssertEqual(try resolve([2]), [2])
            XCTAssertEqual(try resolve([2, 1]), [1, 2])
            XCTAssertEqual(try resolve([0, 1, 2]), [0, 1, 2])
            XCTAssertThrowsError(try resolve([]))
            XCTAssertThrowsError(try resolve([-1]))
            XCTAssertThrowsError(try resolve([1, 3]))
        }
    }

    func testSavedSourceIsReusedAndStaleTracksNeverFallBackToMix() throws {
        let item = recording
        func resolve(_ saved: [Int]?, tracks: [Int] = [8, 9, 10], selection: Set<Int>? = nil) throws -> [Int] {
            try SpeakerMicrophones.resolve(item, trackIDs: tracks, selection: selection, hasTranscript: true, saved: saved)
        }
        XCTAssertEqual(try resolve([2]), [2])
        XCTAssertEqual(try resolve(nil), [1])
        XCTAssertThrowsError(try resolve([2], selection: [1]))
        XCTAssertThrowsError(try resolve(nil, selection: [2]))
        XCTAssertThrowsError(try resolve([2], tracks: [8, 9]))
        XCTAssertThrowsError(try resolve([2], tracks: [8, 10, 9]))
        XCTAssertThrowsError(try resolve([2, 2]))
        XCTAssertThrowsError(try resolve([]))
    }

    @MainActor
    func testManualReviewPersistsOnlyNewMicrophoneChoicesAndPreservesCorrections() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TranscriptStore(folder: folder)
        let old = UUID(), fresh = UUID()
        let word = TranscriptWord(text: "Hello", start: .zero, duration: Time(seconds: 0.3))
        var corrected = Transcript(mediaID: old, locale: "en", words: [word])
        corrected.words[0].speakerCleared = true
        try store.save(corrected, streams: [2])
        let heard = Transcript(mediaID: fresh, locale: "en", words: [word])
        let notice = try await EditorModel.publishSpeakerDetection([fresh: heard], hasSpeaker: false,
            timelineMedia: [old, fresh], inputs: [old, fresh], streams: [old: [1], fresh: [1, 2]], to: store)
        XCTAssertNotNil(notice)
        let restored = TranscriptStore(folder: folder)
        XCTAssertEqual(restored.transcript(old), corrected)
        XCTAssertEqual(restored.sourceStreams(old), [2])
        XCTAssertEqual(restored.transcript(fresh), heard)
        XCTAssertEqual(restored.sourceStreams(fresh), [1, 2])
    }
}
