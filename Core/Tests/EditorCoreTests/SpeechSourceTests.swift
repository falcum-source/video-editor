import XCTest
@testable import EditorCore

final class SpeechSourceTests: XCTestCase {
    /// Compare the whole ordered result with the original per-clip traversal,
    /// independently resolving the link and media with first-match searches.
    private func compare(_ project: Project, file: StaticString = #filePath, line: UInt = #line) {
        func plays(_ clip: Clip, _ track: Track) -> Bool {
            guard project.hasSound(clip) else { return false }
            guard track.kind == .video, let link = clip.linkID, let at = project.locate(clip.id),
                  project.tracks[at.track].kind == .video else { return true }
            return !project.tracks.contains { candidate in
                candidate.kind == .audio && candidate.clips.contains { $0.linkID == link && $0.mediaID == clip.mediaID }
            }
        }
        let eligible = project.tracks.map { track in track.clips.filter { plays($0, track) } }
        let sources = project.captionAudioSources()
        let trackIDs = project.tracks.indices.compactMap { eligible[$0].isEmpty ? nil : project.tracks[$0].id }
        XCTAssertEqual(sources.map(\.trackID), trackIDs, file: file, line: line)
        let voice = eligible.joined().contains { project.mediaItem($0.mediaID)?.likelyVoiceStreams.isEmpty == false }
        XCTAssertEqual(project.captionsPreferVoiceStreams, voice, file: file, line: line)
        for audible in [true, false] {
            var clips: [Clip] = [], owners: [UUID] = [], missing: [UUID] = []
            for (i, track) in project.tracks.enumerated() where !audible || !track.muted {
                for clip in eligible[i] where clip.isEnabled && !clip.muted {
                    clips.append(clip)
                    owners.append(track.id)
                    if !missing.contains(clip.mediaID) { missing.append(clip.mediaID) }
                }
            }
            let actual = project.transcribedClips(audibleOnly: audible)
            XCTAssertEqual(actual.map(\.clip), clips, file: file, line: line)
            XCTAssertEqual(actual.map(\.trackID), owners, file: file, line: line)
            if !audible { XCTAssertEqual(project.untranscribedMedia([:]), missing, file: file, line: line) }
        }
    }

    func testDisabledPartnerStillSuppressesPictureBeforeAndAfterNesting() throws {
        var p = Project(name: "Recording")
        let source = gameRecording()
        p.media = [source]
        let picture = try p.insert(media: source.id, inTrack: p.videoTracks[0].id, at: .zero, streams: .separate)
        let audio = p.tracks.indices.filter { p.tracks[$0].kind == .audio }
        for i in audio where !p.tracks[i].clips.isEmpty { p.tracks[i].clips[0].isEnabled = false }
        compare(p)
        XCTAssertTrue(p.transcribedClips().isEmpty)
        let scene = try p.nest(clipIDs: [picture.id], name: "Scene")
        compare(p)
        let compound = try XCTUnwrap(p.clip(scene))
        compare(try XCTUnwrap(p.focused(on: compound.mediaID)))
        compare(p.flattenedForPlayback())
    }

    func testMixedTrackTraversalMatchesFirstLookup() {
        var seed: UInt64 = 311
        func choose(_ count: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return Int(seed >> 32) % count
        }
        for _ in 0..<32 {
            var p = Project(name: "Review")
            let kinds: [MediaKind] = [.audio, .video, .image, .title, .sequence, .adjustment]
            let step = FrameRate.fps30.frame
            p.media = kinds.map { MediaItem(name: $0.rawValue, kind: $0, fileName: "", duration: step, hasAudio: true) }
            let game = gameRecording()
            p.media.append(game)
            var duplicate = game
            duplicate.hasAudio = false
            duplicate.audioStreams = nil
            if choose(2) == 1 { p.media.insert(duplicate, at: 0) } else { p.media.append(duplicate) }
            let ids = p.media.map(\.id) + [UUID()]
            let links = [UUID(), UUID(), UUID()]
            let sharedID = UUID()
            p.tracks = []
            for i in 0..<4 {
                var track = Track(kind: choose(2) == 0 ? .audio : .video, name: "T\(i)", muted: choose(3) == 0)
                track.hidden = choose(2) == 0
                for j in 0..<16 {
                    var clip = Clip(mediaID: ids[choose(ids.count)], start: FrameRate.fps30.time(ofFrame: Int64(j)), duration: step)
                    if choose(4) == 0 { clip.id = sharedID }
                    if choose(3) != 0 { clip.linkID = links[choose(links.count)] }
                    clip.muted = choose(5) == 0
                    clip.isEnabled = choose(5) != 0
                    clip.freeze = choose(7) == 0
                    track.clips.append(clip)
                }
                p.tracks.append(track)
            }
            compare(p)
        }
    }
}
