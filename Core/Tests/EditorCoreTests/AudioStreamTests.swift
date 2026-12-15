import XCTest
@testable import EditorCore

/// A game recording with three sound tracks: the game (stereo), a microphone and voice chat (mono).
func gameRecording(duration: Time = s(20)) -> MediaItem {
    var item = MediaItem(name: "match", kind: .video, fileName: "match.mov", duration: duration, width: 1920,
                         height: 1080, frameRate: .fps60, hasAudio: true)
    item.audioStreams = [
        MediaAudioStream(index: 0, trackID: 2, channels: 2, name: "Game", duration: duration),
        MediaAudioStream(index: 1, trackID: 3, channels: 1, name: "Mic", duration: duration),
        MediaAudioStream(index: 2, trackID: 4, channels: 1, name: nil, duration: duration),
    ]
    return item
}

/// A project with the game recording in it (and the usual test media).
func makeGameProject() -> (Project, game: UUID, v1: UUID, a1: UUID) {
    var (p, _, _, _, v1, a1) = makeProject()
    let game = gameRecording()
    p.media.append(game)
    return (p, game.id, v1, a1)
}

final class AudioStreamTests: XCTestCase {
    func soundClips(_ p: Project, of clip: Clip) -> [Clip] {
        p.linkedClips(of: clip.id).filter { c in p.locate(c.id).map { p.tracks[$0.track].kind == .audio } == true }
            .sorted { $0.audioStreamIndex < $1.audioStreamIndex }
    }

    func testCountsAndVoiceStreams() {
        let game = gameRecording()
        XCTAssertEqual(game.audioStreamCount, 3)
        XCTAssertEqual(game.likelyVoiceStreams, [1])
        var unnamed = game
        unnamed.audioStreams = unnamed.audioStreams!.map { var s = $0; s.name = nil; return s }
        XCTAssertEqual(unnamed.likelyVoiceStreams, [1, 2], "mono tracks next to a stereo one")
        let (p, video, audio, image, _, _) = makeProject()
        XCTAssertEqual(p.mediaItem(video)!.audioStreamCount, 1, "not noted: one stream, as before")
        XCTAssertEqual(p.mediaItem(audio)!.audioStreamCount, 1)
        XCTAssertEqual(p.mediaItem(image)!.audioStreamCount, 0)
        XCTAssertEqual(p.mediaItem(video)!.likelyVoiceStreams, [])
        XCTAssertEqual(game.audioStreams![1].label, "Track 2 · Mic · mono")
        XCTAssertEqual(game.audioStreams![2].label, "Track 3 · mono")
    }

    func testClipStreams() {
        var clip = Clip(mediaID: UUID(), start: .zero, duration: s(1))
        XCTAssertEqual(clip.audioStreams(of: 3), [0])
        XCTAssertEqual(clip.audioStreams(of: 0), [])
        clip.audioStream = 2
        XCTAssertEqual(clip.audioStreams(of: 3), [2])
        XCTAssertEqual(clip.audioStreams(of: 2), [], "a stream the media doesn't have plays nothing")
        clip.audioStream = Clip.allAudioStreams
        XCTAssertEqual(clip.audioStreams(of: 3), [0, 1, 2])
        XCTAssertEqual(clip.audioStreamIndex, 0)
    }

    func testPlacingGivesOneLinkedClipPerStream() throws {
        var (p, game, v1, a1) = makeGameProject()
        let picture = try p.insert(media: game, inTrack: v1, at: s(1))
        let sounds = soundClips(p, of: picture)
        XCTAssertEqual(sounds.map(\.audioStream), [nil, 1, 2])
        XCTAssertEqual(p.audioTracks.count, 3, "two audio tracks added")
        XCTAssertEqual(p.locate(sounds[0].id)!.track, try p.trackIndex(a1))
        XCTAssertEqual(Set(sounds.map { p.locate($0.id)!.track }).count, 3)
        XCTAssertTrue(sounds.allSatisfy { $0.start == picture.start && $0.duration == picture.duration && $0.linkID == picture.linkID })
        XCTAssertFalse(p.playsOwnSound(picture))
        XCTAssertEqual(p.problems(), [])

        // Placed again later: the same tracks are free there.
        let again = try p.insert(media: game, inTrack: v1, at: s(30))
        XCTAssertEqual(p.audioTracks.count, 3)
        XCTAssertEqual(soundClips(p, of: again).map(\.audioStream), [nil, 1, 2])
        // And over the first: the free tracks below are used, new ones added.
        _ = try p.insert(media: game, inTrack: p.addTrack(.video), at: s(2))
        XCTAssertEqual(p.audioTracks.count, 6)
        XCTAssertEqual(p.problems(), [])
    }

    func testPlacingMerged() throws {
        var (p, game, v1, _) = makeGameProject()
        let one = try p.insert(media: game, inTrack: v1, at: .zero, streams: .merged)
        XCTAssertEqual(soundClips(p, of: one).map(\.audioStream), [Clip.allAudioStreams])
        XCTAssertEqual(p.audioTracks.count, 1)
        XCTAssertEqual(p.audioStreams(of: soundClips(p, of: one)[0]), [0, 1, 2])
        // The project's choice.
        p.settings.audioStreamLayout = .merged
        let two = try p.append(media: game, toTrack: v1)
        XCTAssertEqual(soundClips(p, of: two).count, 1)
        // A per-placing choice beats it.
        let three = try p.append(media: game, toTrack: v1, streams: .separate)
        XCTAssertEqual(soundClips(p, of: three).count, 3)
        // Without linking, the picture plays them all itself.
        let own = try p.append(media: game, toTrack: v1, linkSound: false)
        XCTAssertEqual(own.audioStream, Clip.allAudioStreams)
        XCTAssertTrue(p.playsOwnSound(own))
        XCTAssertEqual(p.problems(), [])
    }

    func testPlacingWithRippleAndOverwrite() throws {
        for mode in [PlaceMode.ripple, .overwrite] {
            var (p, game, v1, a1) = makeGameProject()
            let video = p.media[0].id
            _ = try p.insert(media: video, inTrack: v1, at: .zero)
            let picture = try p.insert(media: game, inTrack: v1, at: s(4), mode: mode)
            XCTAssertEqual(soundClips(p, of: picture).count, 3, "\(mode)")
            XCTAssertEqual(p.locate(soundClips(p, of: picture)[0].id)!.track, try p.trackIndex(a1))
            XCTAssertEqual(p.problems(), [], "\(mode)")
        }
    }

    func testSoundAloneOnAnAudioTrack() throws {
        var (p, game, _, a1) = makeGameProject()
        let first = try p.insert(media: game, inTrack: a1, at: s(2))
        let all = p.linkedClips(of: first.id).sorted { $0.audioStreamIndex < $1.audioStreamIndex }
        XCTAssertEqual(all.map(\.audioStream), [nil, 1, 2])
        XCTAssertEqual(p.locate(first.id)!.track, try p.trackIndex(a1))
        XCTAssertEqual(p.problems(), [])
        // Merged, or not linked: one clip of them all.
        let merged = try p.insert(media: game, inTrack: a1, at: s(40), streams: .merged)
        XCTAssertEqual(merged.audioStream, Clip.allAudioStreams)
        XCTAssertNil(merged.linkID)
        let lone = try p.insert(media: game, inTrack: a1, at: s(80), linkSound: false)
        XCTAssertEqual(lone.audioStream, Clip.allAudioStreams)
        for mode in [PlaceMode.ripple, .overwrite] {
            let placed = try p.insert(media: game, inTrack: a1, at: s(1), mode: mode)
            XCTAssertEqual(p.linkedClips(of: placed.id).count, 3)
        }
        XCTAssertEqual(p.problems(), [])
    }

    func testEditsKeepEachClipsStream() throws {
        var (p, game, v1, _) = makeGameProject()
        let picture = try p.insert(media: game, inTrack: v1, at: .zero)
        // Split: both halves keep their streams.
        let halves = try p.split(picture.id, at: s(5))
        XCTAssertEqual(soundClips(p, of: p.clip(halves.right)!).map(\.audioStream), [nil, 1, 2])
        XCTAssertEqual(soundClips(p, of: p.clip(halves.left)!).map(\.audioStream), [nil, 1, 2])
        // Trim and move.
        _ = try p.trimStart(halves.left, to: s(1))
        _ = try p.move(halves.right, toTrack: v1, start: s(40))
        XCTAssertEqual(soundClips(p, of: p.clip(halves.right)!).map(\.audioStream), [nil, 1, 2])
        XCTAssertTrue(soundClips(p, of: p.clip(halves.right)!).allSatisfy { $0.start == s(40) })
        // Ripple delete moves every stream's track along.
        try p.remove(halves.left, ripple: true)
        XCTAssertEqual(p.problems(), [])
        // Duplicate.
        let copy = try p.duplicate(halves.right)
        XCTAssertEqual(soundClips(p, of: copy).map(\.audioStream), [nil, 1, 2])
        XCTAssertEqual(p.problems(), [])
    }

    func testCopyPasteAndNestingKeepStreams() throws {
        var (p, game, v1, _) = makeGameProject()
        let picture = try p.insert(media: game, inTrack: v1, at: .zero)
        let group = p.linkedClips(of: picture.id).map(\.id)
        let board = try ClipClipboard.decode(try p.copy(clips: group).encoded())
        let pasted = try p.paste(board, at: s(30))
        let streams = pasted.compactMap { id in p.clip(id) }.filter { p.locate($0.id).map { p.tracks[$0.track].kind == .audio } == true }
            .map(\.audioStreamIndex).sorted()
        XCTAssertEqual(streams, [0, 1, 2])
        let compound = try p.nest(clipIDs: group)
        let seq = try XCTUnwrap(p.clip(compound)).mediaID
        let inside = try XCTUnwrap(p.sequenceTracks(seq)).flatMap(\.clips).filter { $0.mediaID == game }
        XCTAssertEqual(Set(inside.map(\.audioStreamIndex)), [0, 1, 2])
        let flat = p.flattenedForPlayback()
        XCTAssertEqual(Set(flat.tracks.flatMap(\.clips).filter { $0.mediaID == game && $0.start < s(30) }.map(\.audioStreamIndex)),
                       [0, 1, 2])
        XCTAssertEqual(p.problems(), [])
    }

    func testChangeMergeAndSeparate() throws {
        var (p, game, v1, _) = makeGameProject()
        let picture = try p.insert(media: game, inTrack: v1, at: .zero)
        let mic = soundClips(p, of: picture)[1]
        try p.setAudioStream(mic.id, to: 2)
        XCTAssertEqual(p.clip(mic.id)?.audioStream, 2)
        try p.setAudioStream(mic.id, to: 0)
        XCTAssertNil(p.clip(mic.id)?.audioStream, "the first stream is saved as none")
        XCTAssertThrowsError(try p.setAudioStream(mic.id, to: 3)) { XCTAssertEqual($0 as? EditError, .outOfRange) }
        XCTAssertThrowsError(try p.setAudioStream(mic.id, to: -2)) { XCTAssertEqual($0 as? EditError, .outOfRange) }
        try p.setAudioStream(mic.id, to: 1)

        // Merge from the picture: one sound clip left, on the top audio track, playing all of them.
        let kept = try p.mergeAudioStreams(picture.id)
        XCTAssertEqual(kept.audioStream, Clip.allAudioStreams)
        XCTAssertEqual(soundClips(p, of: picture).map(\.id), [kept.id])
        XCTAssertEqual(p.problems(), [])

        // And back: three clips again, linked.
        let separated = try p.separateAudioStreams(kept.id)
        XCTAssertEqual(separated.map(\.audioStream), [nil, 1, 2])
        XCTAssertEqual(soundClips(p, of: picture).count, 3)
        XCTAssertEqual(p.problems(), [])
        // Nothing missing: nothing added.
        XCTAssertEqual(try p.separateAudioStreams(picture.id).count, 3)

        // A picture playing its own sound becomes silent, with a clip per stream linked to it.
        let own = try p.append(media: game, toTrack: v1, linkSound: false)
        let made = try p.separateAudioStreams(own.id)
        XCTAssertEqual(made.map(\.audioStream), [nil, 1, 2])
        XCTAssertFalse(p.playsOwnSound(p.clip(own.id)!))
        XCTAssertEqual(p.problems(), [])

        // A one-stream file can't be separated.
        let plain = try p.append(media: p.media[0].id, toTrack: v1)
        XCTAssertThrowsError(try p.separateAudioStreams(plain.id)) { XCTAssertEqual($0 as? EditError, .outOfRange) }
    }

    func testReplaceWithFewerStreams() throws {
        var (p, game, v1, _) = makeGameProject()
        let video = p.media[0].id
        let picture = try p.insert(media: game, inTrack: v1, at: .zero)
        _ = try p.trimEnd(picture.id, to: s(5))   // the other video is 10 s long
        let replaced = try p.replaceClipMedia(picture.id, with: video)
        XCTAssertEqual(replaced.count, 2, "the picture and the first stream's clip")
        XCTAssertEqual(soundClips(p, of: picture).map(\.audioStream), [nil])
        XCTAssertEqual(p.problems(), [])
        // A lone clip of stream 3 replaced by one-stream media plays its first.
        let lone = try p.insert(media: game, inTrack: p.audioTracks[2].id, at: s(40), streams: .merged)
        try p.setAudioStream(lone.id, to: 2)
        _ = try p.trimEnd(lone.id, to: s(45))
        _ = try p.replaceClipMedia(lone.id, with: p.media[1].id)
        XCTAssertNil(p.clip(lone.id)?.audioStream)
        XCTAssertEqual(p.problems(), [])
    }

    func testThreePointEditAndMulticam() throws {
        var (p, game, v1, a1) = makeGameProject()
        let placed = try p.sourceEdit(media: game, mode: .overwrite, at: .zero, videoTrack: v1, audioTrack: a1)
        XCTAssertEqual(placed.count, 4)
        XCTAssertEqual(placed.dropFirst().map(\.audioStream), [nil, 1, 2])
        XCTAssertEqual(p.problems(), [])
        p.settings.audioStreamLayout = .merged
        let merged = try p.sourceEdit(media: game, mode: .insert, at: s(50), videoTrack: v1, audioTrack: a1)
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[1].audioStream, Clip.allAudioStreams)

        let seq = try p.createMulticam(media: [game, p.media[0].id], sync: .start)
        let angle = try XCTUnwrap(p.sequenceTracks(seq)).filter { $0.kind == .audio }.flatMap(\.clips)
        XCTAssertEqual(angle.first { $0.mediaID == game }?.audioStream, Clip.allAudioStreams)
        XCTAssertNil(angle.first { $0.mediaID != game }?.audioStream)
        XCTAssertEqual(p.problems(), [])
    }

    func testSavedFiles() throws {
        var (p, game, v1, _) = makeGameProject()
        _ = try p.insert(media: game, inTrack: v1, at: .zero)
        p.settings.audioStreamLayout = .merged
        let data = try ProjectFile.encode(p)
        XCTAssertEqual(try ProjectFile.decode(data), p)

        // Older files: no streams noted, no stream on clips, layout separate; and nothing new is written for them.
        let (old, _, _, _, _, _) = makeProject()
        var plain = old
        _ = try plain.append(media: plain.media[0].id, toTrack: plain.tracks[0].id)
        let text = String(decoding: try ProjectFile.encode(plain), as: UTF8.self)
        XCTAssertFalse(text.contains("audioStream"))
        XCTAssertFalse(text.contains("audioStreamLayout"))
        let back = try ProjectFile.decode(Data(text.utf8))
        XCTAssertEqual(back.settings.audioStreamLayout, .separate)
        XCTAssertNil(back.media[0].audioStreams)

        // A stream saved with only its index (a hand-made or newer file's minimum).
        let stream = try JSONDecoder().decode(MediaAudioStream.self, from: Data(#"{"index":1}"#.utf8))
        XCTAssertEqual(stream, MediaAudioStream(index: 1))
    }

    func testArchiveTrimmingShortensStreams() throws {
        var (p, game, v1, _) = makeGameProject()
        _ = try p.insert(media: game, inTrack: v1, at: .zero)
        let trimmed = p.trimmingMedia([game: MediaTrim(range: TimeRange(start: s(2), duration: s(10)), fileName: "match-cut.mov")])
        XCTAssertEqual(trimmed.mediaItem(game)?.audioStreams?.map(\.duration), [s(10), s(10), s(10)])
    }

    func testProblemsCatchAStreamTheMediaDoesntHave() throws {
        var (p, game, v1, _) = makeGameProject()
        let picture = try p.insert(media: game, inTrack: v1, at: .zero)
        let at = p.locate(soundClips(p, of: picture)[2].id)!
        p.tracks[at.track].clips[at.clip].audioStream = 5
        XCTAssertTrue(p.problems().contains("audio stream the media doesn't have"))
    }
}

/// Random edits with files that have several sound tracks (EditTests' random-edit test, cases 92–95).
enum StreamEdits {
    static func random<R: RandomNumberGenerator>(_ project: inout Project, kind: Int, clip: Clip?, time: Time,
                                                 dice: inout R) throws {
        // On a copy: a failed edit must change nothing, the media brought in and the layout included.
        var p = project
        try edit(&p, kind: kind, clip: clip, time: time, dice: &dice)
        project = p
    }

    static func edit<R: RandomNumberGenerator>(_ p: inout Project, kind: Int, clip: Clip?, time: Time,
                                               dice: inout R) throws {
        // The game recording, brought in the first time it is wanted.
        let game: UUID
        if let found = p.media.first(where: { $0.audioStreamCount > 1 }) {
            game = found.id
        } else {
            let item = gameRecording(duration: s(Double.random(in: 1...30, using: &dice)))
            p.media.append(item)
            game = item.id
        }
        switch kind {
        case 92:
            guard p.tracks.count < 14 else { return }
            let track = p.tracks.randomElement(using: &dice)!
            let mode = [PlaceMode.nearestFree, .ripple, .overwrite].randomElement(using: &dice)!
            let streams: AudioStreamLayout? = [nil, .separate, .merged].randomElement(using: &dice)!
            try p.insert(media: game, inTrack: track.id, at: time, mode: mode,
                         linkSound: Int.random(in: 0..<4, using: &dice) > 0, streams: streams)
        case 93:
            guard let clip else { return }
            try p.setAudioStream(clip.id, to: Int.random(in: -2...3, using: &dice))
        case 94:
            guard let clip, p.tracks.count < 14 else { return }
            if Bool.random(using: &dice) { try p.mergeAudioStreams(clip.id) } else { try p.separateAudioStreams(clip.id) }
        default:
            guard p.tracks.count < 14 else { return }
            let a = p.audioTracks.randomElement(using: &dice)?.id
            let v = Bool.random(using: &dice) ? p.videoTracks.randomElement(using: &dice)?.id : nil
            p.settings.audioStreamLayout = Bool.random(using: &dice) ? .separate : .merged
            try p.sourceEdit(media: game, mode: Bool.random(using: &dice) ? .insert : .overwrite, at: time,
                             videoTrack: v, audioTrack: a)
        }
    }
}

final class CaptionListeningTests: XCTestCase {
    func heard(_ p: Project) -> [(stream: Int, muted: Bool)] {
        p.tracks.flatMap { track in
            p.soundingClips(on: track).filter { p.mediaItem($0.mediaID)?.audioStreamCount ?? 0 > 1 }
                .map { (stream: $0.audioStream ?? 0, muted: $0.muted || track.muted) }
        }
    }

    func testAutomaticListensToTheVoiceStream() throws {
        var (p, game, v1, _) = makeGameProject()
        _ = try p.insert(media: game, inTrack: v1, at: .zero)
        XCTAssertTrue(p.captionsPreferVoiceStreams)
        let listening = p.captionListening(.automatic)
        let unmuted = heard(listening).filter { !$0.muted }.map(\.stream)
        XCTAssertEqual(unmuted, [1], "only the microphone")
        XCTAssertEqual(p.captionListening(.everything), p)
    }

    func testAutomaticFindsTheVoiceTheTimelineDoesntPlay() throws {
        // Placed merged (or before streams were split): the clip plays them all; captions hear the mic alone.
        var (p, game, v1, _) = makeGameProject()
        _ = try p.insert(media: game, inTrack: v1, at: .zero, streams: .merged)
        XCTAssertEqual(heard(p.captionListening(.automatic)).filter { !$0.muted }.map(\.stream), [1])
        // Two voice streams (no names, two mono tracks): the second on a track of its own.
        var (q, game2, v, _) = makeGameProject()
        let m = q.media.firstIndex { $0.id == game2 }!
        q.media[m].audioStreams = q.media[m].audioStreams!.map { var s = $0; s.name = nil; return s }
        let clip = try q.insert(media: game2, inTrack: v, at: .zero, linkSound: false)
        XCTAssertEqual(clip.audioStream, Clip.allAudioStreams)
        let listening = q.captionListening(.automatic)
        XCTAssertEqual(heard(listening).filter { !$0.muted }.map(\.stream).sorted(), [1, 2])
        XCTAssertEqual(listening.tracks.count, q.tracks.count + 1)
    }

    func testNothingChangesWithoutVoiceStreams() throws {
        var (p, video, audio, _, v1, a1) = makeProject()
        _ = try p.insert(media: video, inTrack: v1, at: .zero)
        _ = try p.insert(media: audio, inTrack: a1, at: s(20))
        XCTAssertFalse(p.captionsPreferVoiceStreams)
        XCTAssertEqual(p.captionListening(.automatic), p)
    }

    func testChosenTracks() throws {
        var (p, game, v1, a1) = makeGameProject()
        _ = try p.insert(media: game, inTrack: v1, at: .zero)
        let sources = p.captionAudioSources()
        XCTAssertEqual(sources.map(\.kind), [.audio, .audio, .audio])
        XCTAssertEqual(sources.map(\.looksLikeVoice), [false, true, false])
        XCTAssertEqual(sources[1].streams, ["Track 2 · Mic · mono"])
        p.tracks[p.tracks.firstIndex { $0.id == sources[1].trackID }!].muted = true
        let listening = p.captionListening(.tracks([sources[1].trackID]))
        XCTAssertEqual(listening.tracks.filter { !$0.muted }.map(\.id), [sources[1].trackID])
        XCTAssertEqual(sources[0].trackID, a1)
    }
}

final class SpeechPresenceTests: XCTestCase {
    let rate = 16_000.0

    func signal(seconds: Double, _ value: (Double) -> Double) -> [Float] {
        (0..<Int(seconds * rate)).map { Float(value(Double($0) / rate)) }
    }

    func testSilence() {
        let quiet = SpeechPresence.analyze([Float](repeating: 0, count: 32_000), sampleRate: rate)
        XCTAssertTrue(quiet.isSilent)
        XCTAssertFalse(quiet.mayHaveSpeech)
        XCTAssertEqual(quiet.seconds, 2, accuracy: 0.001)
        XCTAssertTrue(SpeechPresence.analyze([], sampleRate: rate).isSilent)
    }

    func testSyllablesLookLikeSpeech() {
        // A voice-like buzz (150 Hz and its harmonics up to 3 kHz) switched on and off four times a second.
        let voice = signal(seconds: 4) { t in
            let on = sin(2 * .pi * 4 * t) > 0 ? 1.0 : 0.0
            return on * (1...20).reduce(0.0) { $0 + 0.02 * sin(2 * .pi * 150 * Double($1) * t) }
        }
        let found = SpeechPresence.analyze(voice, sampleRate: rate)
        XCTAssertFalse(found.isSilent)
        XCTAssertTrue(found.mayHaveSpeech, "\(found)")
        XCTAssertGreaterThan(found.activeSeconds, 1.5)
    }

    func testSteadySoundIsNotSpeech() {
        let hum = SpeechPresence.analyze(signal(seconds: 4) { 0.3 * sin(2 * .pi * 1000 * $0) }, sampleRate: rate)
        XCTAssertFalse(hum.isSilent)
        XCTAssertGreaterThan(hum.activeSeconds, 3)
        XCTAssertFalse(hum.mayHaveSpeech, "\(hum)")
        var dice = RandomEditTests.Dice(state: 7)
        let noise = (0..<64_000).map { _ in Float.random(in: -0.2...0.2, using: &dice) }
        XCTAssertFalse(SpeechPresence.analyze(noise, sampleRate: rate).mayHaveSpeech)
        // Too low to hear in the speech band: a deep rumble.
        let rumble = SpeechPresence.analyze(signal(seconds: 2) { 0.5 * sin(2 * .pi * 40 * $0) }, sampleRate: rate)
        XCTAssertLessThan(rumble.activeSeconds, 0.5)
    }

    func testCombined() {
        let a = SpeechPresence(loudestDB: -20, activeSeconds: 1, speechLikeSeconds: 0.5, seconds: 2)
        let b = SpeechPresence(loudestDB: -10, activeSeconds: 2, speechLikeSeconds: 1, seconds: 3)
        XCTAssertEqual(SpeechPresence.combined([a, b]), SpeechPresence(loudestDB: -10, activeSeconds: 3, speechLikeSeconds: 1.5, seconds: 5))
    }
}

final class StreamWaveformTests: XCTestCase {
    func testCombinedTakesTheOutline() {
        var quiet = WaveformBuilder(sampleRate: 1000, channels: 1, samplesPerPeak: 4)
        quiet.append([Float](repeating: 0.1, count: 8) + [Float](repeating: -0.1, count: 8))
        var loud = WaveformBuilder(sampleRate: 1000, channels: 1, samplesPerPeak: 4)
        loud.append([Float](repeating: 0.8, count: 4) + [Float](repeating: -0.5, count: 20))
        let a = quiet.finish(), b = loud.finish()
        let both = Waveform.combined([a, b])!
        XCTAssertEqual(both.sampleCount, 24)
        let peaks = both.peaks(in: TimeRange(start: .zero, duration: Time(seconds: 0.016)), count: 4)
        XCTAssertGreaterThan(peaks.high[0], 0.7)
        XCTAssertLessThan(peaks.low[2], -0.4)
        XCTAssertEqual(Waveform.combined([a]), a)
        XCTAssertNil(Waveform.combined([]))
        var other = WaveformBuilder(sampleRate: 48_000, channels: 1)
        other.append([0.5])
        XCTAssertEqual(Waveform.combined([a, other.finish()]), a)
    }
}
