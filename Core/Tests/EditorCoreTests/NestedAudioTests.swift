import XCTest
@testable import EditorCore

final class NestedAudioTests: XCTestCase {
    /// One entry for each actual sound input, in stream order within the clip.
    private func heard(_ project: Project, at time: Time = s(1)) -> [[Int]] {
        let flat = project.flattenedForPlayback()
        var voices = [[Int]]()
        for track in flat.tracks where flat.isAudible(track) {
            for clip in track.clips where !clip.muted && clip.isEnabled && clip.range.contains(time)
                && !flat.isCompoundClip(clip) && flat.playsOwnSound(clip) {
                voices.append(flat.audioStreams(of: clip))
            }
        }
        return voices.sorted { $0.lexicographicallyPrecedes($1) }
    }

    func testSplitAndMergedStreamsNestedOnTheirOwnSoundHost() throws {
        var (p, game, v, _) = makeGameProject()
        let split = try p.append(media: game, toTrack: v, streams: .separate)
        let merged = try p.append(media: game, toTrack: v, streams: .merged)
        try p.setReversed(merged.id, true)
        let later = merged.start + s(1)
        XCTAssertEqual(heard(p), [[0], [1], [2]])
        XCTAssertEqual(heard(p, at: later), [[0, 1, 2]])
        let id = try p.nest(clipIDs: [split.id, merged.id])
        let picture = try XCTUnwrap(p.clip(id))
        let partner = try XCTUnwrap(p.linkedSound(of: picture))
        let track = try XCTUnwrap(p.audioTracks.first { $0.clips.contains(partner) })
        XCTAssertEqual(heard(p), [[0], [1], [2]])
        XCTAssertEqual(heard(p, at: later), [[0, 1, 2]])
        try p.setTrackMuted(track.id, true)
        XCTAssertEqual(heard(p), [])
        XCTAssertEqual(heard(p, at: later), [])
        XCTAssertFalse(RenderPlan.videoSegments(p).isEmpty)
        XCTAssertEqual(p.problems(), [])
    }

    func testMutedOrDisabledSoundNeverFallsBackToTheNestedPicturesFirstStream() throws {
        var (p, game, v, _) = makeGameProject()
        let split = try p.append(media: game, toTrack: v, streams: .separate)
        let inner = try p.nest(clipIDs: [split.id])
        _ = try p.nest(clipIDs: [inner])
        let index = try XCTUnwrap(p.nested.firstIndex { $0.tracks.contains { t in t.clips.contains { $0.mediaID == game } } })
        let lanes = p.nested[index].tracks.indices.filter { p.nested[index].tracks[$0].kind == .audio }
        XCTAssertEqual(lanes.count, 3)
        for lane in lanes {
            let voice = try XCTUnwrap(p.nested[index].tracks[lane].clips.first)
            if voice.audioStreamIndex == 1 { p.nested[index].tracks[lane].clips[0].isEnabled = false }
            if voice.audioStreamIndex == 0 { p.nested[index].tracks[lane].muted = true }
        }
        XCTAssertEqual(heard(p), [[2]])
        for lane in lanes { p.nested[index].tracks[lane].muted = true }
        XCTAssertEqual(heard(p), [])
        XCTAssertEqual(p.problems(), [])
    }

    func testReusedPictureAudioUsesTheNewSoundHostIncludingItsMuteAndFader() throws {
        var (p, game, v, _) = makeGameProject()
        let picture = try p.append(media: game, toTrack: v, linkSound: false)
        let before = heard(p)
        XCTAssertEqual(before, [[0, 1, 2]])
        let id = try p.nest(clipIDs: [picture.id])
        let original = try XCTUnwrap(p.clip(id))
        XCTAssertNil(p.linkedSound(of: original))
        let compound = try p.append(media: original.mediaID, toTrack: v, linkSound: true)
        let time = compound.start + s(1)
        let partner = try XCTUnwrap(p.linkedSound(of: compound))
        let lane = try XCTUnwrap(p.tracks.firstIndex { $0.clips.contains(partner) })
        p.tracks[lane].volume = 0.25
        let flat = p.flattenedForPlayback()
        let audioHost = try XCTUnwrap(flat.tracks.first { t in
            flat.isAudible(t) && t.clips.contains { $0.mediaID == game && !$0.muted && $0.range.contains(time) }
        })
        XCTAssertEqual(audioHost.volume, 0.25)
        XCTAssertTrue(audioHost.hidden)
        XCTAssertEqual(heard(p, at: time), before)
        try p.setTrackMuted(p.tracks[lane].id, true)
        XCTAssertEqual(heard(p, at: time), [])
        XCTAssertEqual(heard(p), before)
        try p.setTrackMuted(p.tracks[lane].id, false)
        p.tracks[0].hidden = true
        XCTAssertEqual(heard(p, at: time), before)
        XCTAssertEqual(p.problems(), [])
    }

    func testUnpairedHostKeepsSoundWhenHiddenAndDoesNotInventAudioWhenMuted() throws {
        var (p, game, v, _) = makeGameProject()
        let picture = try p.append(media: game, toTrack: v, linkSound: false)
        let id = try p.nest(clipIDs: [picture.id])
        let nested = try XCTUnwrap(p.clip(id)).mediaID
        let repeatAt = p.duration
        _ = try p.insert(media: nested, inTrack: v, at: repeatAt, linkSound: false)
        let later = repeatAt + s(1)
        let t = try XCTUnwrap(p.tracks.firstIndex { $0.id == v })
        XCTAssertEqual(heard(p, at: later), [[0, 1, 2]])
        p.tracks[t].hidden = true
        XCTAssertEqual(heard(p, at: later), [[0, 1, 2]])
        p.tracks[t].hidden = false
        p.tracks[t].muted = true
        XCTAssertEqual(heard(p, at: later), [])
        XCTAssertEqual(heard(p), [])
    }

    func testOneFrameWindowBeforeTheDetachedMicrophoneStartsDoesNotLeakCameraSound() throws {
        var (p, game, v, _) = makeGameProject()
        p.settings.frameRate = .ntsc30
        let frame = p.settings.frameRate.time(ofFrame: 1)
        let picture = try p.append(media: game, toTrack: v, streams: .merged)
        let sound = try XCTUnwrap(p.linkedSound(of: picture))
        try p.unlink(picture.id)
        try p.trimStart(sound.id, to: frame)
        let id = try p.nest(clipIDs: [picture.id, sound.id])
        let media = try XCTUnwrap(p.clip(id)).mediaID
        let second = try p.append(media: media, toTrack: v, linkSound: false)
        try p.trimEnd(second.id, to: second.start + frame)
        XCTAssertEqual(heard(p, at: .zero), [])
        XCTAssertEqual(heard(p, at: frame), [[0, 1, 2]])
        XCTAssertEqual(heard(p, at: second.start), [])
        XCTAssertEqual(heard(p, at: second.start + frame), [])
        XCTAssertEqual(p.problems(), [])
    }

    func testPlaybackDoesNotChangeTheSavedNestOrUnnestedAudio() throws {
        var (p, game, v, _) = makeGameProject()
        let picture = try p.append(media: game, toTrack: v, streams: .separate)
        let before = heard(p)
        let id = try p.nest(clipIDs: [picture.id])
        let original = p
        let flat = p.flattenedForPlayback()
        XCTAssertEqual(flat, p.flattenedForPlayback())
        XCTAssertEqual(p, original)
        try p.unnest(id)
        XCTAssertEqual(heard(p), before)
        let visible = try XCTUnwrap(p.videoTracks.flatMap(\.clips).first)
        XCTAssertFalse(visible.muted)
        XCTAssertNotNil(p.linkedSound(of: visible))
        XCTAssertEqual(p.problems(), [])
    }
}
