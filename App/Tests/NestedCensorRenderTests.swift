import EditorCore
import XCTest
@testable import Editor

final class NestedCensorRenderTests: XCTestCase {
    private func edit() throws -> (Project, UUID) {
        var p = Project(name: "Censored take")
        let item = MediaItem(name: "Video", kind: .video, fileName: "clip.mov", duration: Time(seconds: 4),
                             width: 640, height: 480, frameRate: .fps30, hasAudio: true)
        p.media = [item]
        let c = try p.insert(media: item.id, inTrack: p.videoTracks[0].id, at: .zero)
        let file = Transcript(mediaID: item.id, locale: "en", words: [
            TranscriptWord(text: "secret", start: Time(seconds: 1.75), duration: Time(seconds: 0.5))
        ])
        let files = [item.id: file]
        let cleanup = CaptionCleanup(profanity: .hide, extraProfanity: ["secret"])
        let hit = try XCTUnwrap(p.censorHits(files, cleanup: cleanup).first)
        try p.autoCensor(files, choices: [hit.id: .bleep], cleanup: cleanup, pitch: 880, level: 0.1)
        let inner = try p.nest(clipIDs: [c.id])
        let outer = try p.nest(clipIDs: [inner])
        return (p, outer)
    }

    private func inspect(_ p: Project, window: TimeRange, count: Int, protected: Int) {
        let original = p
        var heard: [Clip] = [], painted: [UUID] = []
        ExportSources.visit(p, range: window, video: true, audio: true) { _, clip, picture, audio in
            if audio { heard.append(clip) }
            if picture { painted.append(clip.id) }
        }
        XCTAssertEqual(heard.count, count)
        XCTAssertEqual(heard.filter { $0.censors?.first?.sound == .bleep }.count, protected)
        var pictures: [UUID] = []
        ExportSources.visit(p, range: window, video: true, audio: false) { _, clip, _, _ in pictures.append(clip.id) }
        XCTAssertFalse(standardPictures(p, within: window).isEmpty)
        XCTAssertEqual(painted, pictures)
        XCTAssertEqual(painted, standardPictures(p, within: window))
        XCTAssertEqual(p, original)
    }

    private func standardPictures(_ p: Project, within window: TimeRange) -> [UUID] {
        p.flattenedForPlayback().videoTracks.filter { !$0.hidden }.flatMap(\.clips).filter {
            $0.isEnabled && $0.range.overlaps(window) && p.mediaItem($0.mediaID)?.kind == .video
        }.map(\.id)
    }

    func testCutAndReopenedCompoundOnlyPlaysTheCensoredLane() throws {
        var (p, id) = try edit()
        _ = try p.split(id, at: Time(seconds: 2))
        let window = TimeRange(start: Time(seconds: 1.8), end: Time(seconds: 2.2))
        inspect(p, window: window, count: 2, protected: 2)
        let reopened = try ProjectFile.decode(ProjectFile.encode(p))
        inspect(reopened, window: window, count: 2, protected: 2)
        var replacement = reopened
        replacement.media[0].fileName = "relinked.mov"
        inspect(replacement, window: window, count: 2, protected: 2)
        let host = try XCTUnwrap(p.audioTracks.first { !$0.clips.isEmpty })
        try p.setTrackMuted(host.id, true)
        inspect(p, window: window, count: 0, protected: 0)
    }

    func testPartnerGuardKeepsUnpairedAppearancesOfTheSameRecording() throws {
        var (p, _) = try edit()
        let voice = try XCTUnwrap(p.nested[0].tracks.firstIndex { $0.kind == .audio })
        p.nested[0].tracks[voice].clips[0].isEnabled = false
        let window = TimeRange(start: Time(seconds: 1.8), end: Time(seconds: 2.2))
        inspect(p, window: window, count: 0, protected: 0)
        let second = Clip(mediaID: p.media[0].id, start: .zero, duration: Time(seconds: 4))
        p.tracks.append(Track(kind: .video, name: "Intentional repeat", clips: [second]))
        inspect(p, window: window, count: 1, protected: 0)
    }
}
