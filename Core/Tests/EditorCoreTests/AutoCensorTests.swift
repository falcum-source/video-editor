import XCTest
@testable import EditorCore

final class AutoCensorTests: XCTestCase {
    let rules = CaptionCleanup(profanity: .mask, extraProfanity: ["secret", "pass"], allowedWords: ["pass"])

    func testCensorAllFragmentsOfOneWordWithoutChangingTranscriptEdits() throws {
        var (p, video, _, _, v1, _) = makeProject()
        p.settings.frameRate = .fps30
        p.media[0].audioStreams = [MediaAudioStream(index: 0, name: "Game"), MediaAudioStream(index: 1, name: "Mic")]
        let routes = [video: [1]]
        let picture = try p.insert(media: video, inTrack: v1, at: .zero, streams: .merged)
        let word = TranscriptWord(text: "secret", start: s(1.8), duration: s(0.4))
        var files = [video: Transcript(mediaID: video, locale: "en", words: [word])]
        let cut = try p.split(picture.id, at: s(1.9))
        XCTAssertEqual(p.timelineWords(files).count, 1)
        XCTAssertEqual(p.censorHits(files, cleanup: rules, sourceStreams: routes).count, 2)
        _ = try p.split(cut.right, at: FrameRate.fps30.time(ofFrame: 62))
        XCTAssertTrue(p.timelineWords(files).isEmpty)
        let hits = p.censorHits(files, cleanup: rules, sourceStreams: routes)
        XCTAssertEqual(hits.map(\.clipID), p.audioTracks[0].clips.map(\.id))
        XCTAssertEqual(hits.map(\.range.duration).reduce(.zero, +), word.duration)
        guard hits.count == 3 else { return }
        var selected = p
        let middle = hits[1]
        XCTAssertEqual(p.censorHits(files, cleanup: rules, clipID: middle.clipID, sourceStreams: routes), [middle])
        try selected.autoCensor(files, choices: [middle.id: .mute], cleanup: rules, pitch: 880, level: 1,
                                sourceStreams: routes)
        XCTAssertEqual(selected.audioTracks[0].clips.filter { $0.censors != nil }.map(\.id), [middle.clipID])
        let choices = Dictionary(uniqueKeysWithValues: hits.map { ($0.id, WordCensor.Sound.mute) })
        try p.autoCensor(files, choices: choices, cleanup: rules, pitch: 880, level: 1, sourceStreams: routes)
        XCTAssertTrue(p.videoTracks[0].clips.allSatisfy { $0.censors == nil })
        for clip in p.audioTracks[0].clips {
            XCTAssertEqual(clip.censors?.map(\.stream), [1])
            XCTAssertEqual(clip.censors?.first?.source, word.range)
        }

        // A transcript correction still requires explicit removal on every affected strip.
        files[video]?.words[0].start = s(1.81)
        let previous = p.previousCensors(files, cleanup: rules, sourceStreams: routes)
        XCTAssertEqual(previous.count, 3)
        let before = p
        XCTAssertThrowsError(try p.autoCensor(files, choices: choices, cleanup: rules, pitch: 880, level: 1,
                                              sourceStreams: routes))
        XCTAssertEqual(p, before)
        try p.autoCensor(files, choices: choices, cleanup: rules, pitch: 880, level: 1, removing: Set(previous),
                         sourceStreams: routes)
        XCTAssertTrue(p.previousCensors(files, cleanup: rules, sourceStreams: routes).isEmpty)
    }

    func testCensorTrimmedSliverButNeverTouchAdjacentWords() throws {
        for rate in [FrameRate.fps24, .ntsc30, .ntsc60] {
            for speed in [0.5, 1.0, 2.0] {
                for reverse in [false, true] {
                    var (p, video, _, _, _, _) = makeProject()
                    p.settings.frameRate = rate
                    let frame = rate.frame
                    var clip = Clip(mediaID: video, start: s(2), duration: rate.time(ofFrame: 12), sourceStart: s(1))
                    clip.speed = speed
                    clip.reversed = reverse
                    p.tracks[0].clips = [clip]
                    let edge = clip.sourceRange.end
                    let words = [edge - frame, edge].map {
                        TranscriptWord(text: "secret", start: $0, duration: rate.time(ofFrame: 4))
                    }
                    let files = [video: Transcript(mediaID: video, locale: "en", words: words)]
                    let hits = p.censorHits(files, cleanup: rules, clipID: clip.id)
                    XCTAssertEqual(hits.map(\.index), [0])
                    XCTAssertEqual(hits.first?.range.duration, frame.scaled(by: 1 / speed))
                    XCTAssertEqual(reverse ? hits.first?.start : hits.first?.end, reverse ? clip.start : clip.end)
                }
            }
        }
    }

    func testReviewAndVoiceRouting() throws {
        var (p, video, _, _, _, _) = makeProject()
        p.settings.frameRate = .ntsc30
        var clip = Clip(mediaID: video, start: .zero, duration: FrameRate.ntsc30.frame.scaled(by: 90))
        clip.audioStream = Clip.allAudioStreams
        p.tracks[0].clips = [clip]
        p.media[0].audioStreams = [MediaAudioStream(index: 0, name: "Game"), MediaAudioStream(index: 1, name: "Mic")]
        var files = [video: everySecond(video, ["Secret!", "pass", "secret"])]
        files[video]?.words[2].duration = .zero
        let hits = p.censorHits(files, cleanup: rules)
        XCTAssertEqual(hits.map(\.text), ["Secret!"])
        let hit = try XCTUnwrap(hits.first)
        try p.autoCensor(files, choices: [hit.id: .bleep], cleanup: rules, pitch: 1000, level: 0.3)
        let edit = try XCTUnwrap(p.clip(clip.id)?.censors?.first)
        XCTAssertEqual(edit.stream, 1)
        XCTAssertEqual(edit.interval(in: clip), hit.range)
        XCTAssertEqual(edit.gains(elapsed: 0, duration: 0.5).original, 1)
        XCTAssertEqual(edit.gains(elapsed: 0.01025, duration: 0.5).tone, 0.3, accuracy: 0.001)
        XCTAssertEqual(edit.gains(elapsed: 0.5, duration: 0.5).tone, 0)
        XCTAssertEqual(try JSONDecoder().decode(Clip.self, from: JSONEncoder().encode(p.clip(clip.id))), p.clip(clip.id))
        files[video]?.words[0].text = "allowed"
        XCTAssertTrue(p.censorHits(files, cleanup: rules).isEmpty)
    }

    func testOnlyReviewedCaptionWordsChange() throws {
        var (p, video, _, _, _, _) = makeProject()
        p.tracks[0].clips = [Clip(mediaID: video, start: .zero, duration: s(3))]
        let files = [video: everySecond(video, ["Secret!", "secret"])]
        let words = Project.captionWords(p.timelineWords(files))
        let timed = TimedCaption(text: "Secret! secret", range: TimeRange(start: .zero, duration: s(2)), words: words)
        let track = try p.addCaptions(timed: [timed])
        let first = try XCTUnwrap(p.censorHits(files, cleanup: rules).first)
        try p.autoCensor(files, choices: [first.id: .mute], cleanup: rules, pitch: 880, level: 1)
        let title = try XCTUnwrap(p.track(track)?.clips.first?.title)
        XCTAssertEqual(title.text, "S*****! secret")
        XCTAssertEqual(title.words.map(\.text), ["S*****!", "secret"])
        XCTAssertTrue(p.problems().isEmpty)
    }

    func testCustomAndReverseAreSelfContainedAndAtomic() throws {
        var (p, video, _, _, _, _) = makeProject()
        p.tracks[0].clips = [Clip(mediaID: video, start: .zero, duration: s(3))]
        let files = [video: everySecond(video, ["Secret!", "secret"])]
        let hits = p.censorHits(files, cleanup: rules)
        XCTAssertEqual(hits.count, 2)
        guard hits.count == 2 else { return }
        let choices: [String: WordCensor.Sound] = [hits[0].id: .custom, hits[1].id: .reverse]
        let before = p
        XCTAssertThrowsError(try p.autoCensor(files, choices: choices, cleanup: rules, pitch: 880, level: 1))
        XCTAssertEqual(p, before)
        let input: [Float] = [0, 0.25, 0.5, 0.75, 1]
        let pcm = [hits[0].id: [0: WordCensor.encode(input, reverse: false)],
                   hits[1].id: [0: WordCensor.encode(input, reverse: true)]]
        try p.autoCensor(files, choices: choices, cleanup: rules, pitch: 880, level: 1, replacements: pcm)
        let copy = try ProjectFile.decode(ProjectFile.encode(p))
        let edits = try XCTUnwrap(copy.tracks[0].clips[0].censors)
        XCTAssertEqual(edits.count, 2)
        for edit in edits {
            let value = edit.gains(elapsed: 0.125, duration: 0.5, samples: edit.decoded())
            XCTAssertEqual(value.original, 0)
            XCTAssertEqual(value.tone, edit.sound == .reverse ? 0.75 : 0.25, accuracy: 0.0001)
        }
    }

    func testRefreshRetimedMuteDoesNotStackOrTouchSkippedAudio() throws {
        var (p, video, _, _, _, _) = makeProject()
        let clip = Clip(mediaID: video, start: s(1), duration: s(3))
        p.tracks[0].clips = [clip]
        var files = [video: everySecond(video, ["Secret!", "secret"])]
        let hits = p.censorHits(files, cleanup: rules)
        XCTAssertEqual(hits.count, 2)
        guard hits.count == 2 else { return }
        try p.autoCensor(files, choices: [hits[0].id: .mute, hits[1].id: .bleep], cleanup: rules, pitch: 880, level: 1)
        let before = p
        files[video]?.words[0].speaker = 2
        XCTAssertTrue(p.previousCensors(files, cleanup: rules).isEmpty)
        files[video]?.words[0].start = s(0.1)
        let prior = try XCTUnwrap(p.previousCensors(files, cleanup: rules).first)
        XCTAssertEqual(prior.sound, .mute)
        XCTAssertEqual(prior.timeline.start, s(1))
        XCTAssertThrowsError(try p.autoCensor(files, choices: [hits[0].id: .mute], cleanup: rules, pitch: 880, level: 1))
        XCTAssertEqual(p, before)
        try p.autoCensor(files, choices: [hits[0].id: .mute], cleanup: rules, pitch: 880, level: 1, removing: [prior])
        let edits = try XCTUnwrap(p.clip(clip.id)?.censors)
        XCTAssertEqual(edits.count, 2)
        XCTAssertEqual(edits.first(where: { $0.sound == .mute })?.source.start, s(0.1))
        XCTAssertEqual(edits.first(where: { $0.sound == .bleep }), before.clip(clip.id)?.censors?.last)
        XCTAssertTrue(p.previousCensors(files, cleanup: rules).isEmpty)
        XCTAssertThrowsError(try p.autoCensor(files, choices: [:], cleanup: rules, pitch: 880, level: 1, removing: [prior]))
    }

    func testCorrectedWordNeedsExplicitConsentToUnmute() throws {
        var (p, video, _, _, _, _) = makeProject()
        let clip = Clip(mediaID: video, start: s(1), duration: s(3))
        p.tracks[0].clips = [clip]
        var files = [video: everySecond(video, ["secret"])]
        let hit = try XCTUnwrap(p.censorHits(files, cleanup: rules).first)
        try p.autoCensor(files, choices: [hit.id: .mute], cleanup: rules, pitch: 880, level: 1)
        files[video]?.words[0].text = "allowed"
        XCTAssertTrue(p.censorHits(files, cleanup: rules).isEmpty)
        let prior = try XCTUnwrap(p.previousCensors(files, cleanup: rules).first)
        p.tracks[0].locked = true
        XCTAssertThrowsError(try p.autoCensor(files, choices: [:], cleanup: rules, pitch: 880, level: 1, removing: [prior]))
        XCTAssertEqual(p.clip(clip.id)?.censors?.first?.sound, .mute)
        p.tracks[0].locked = false
        try p.autoCensor(files, choices: [:], cleanup: rules, pitch: 880, level: 1, removing: [prior])
        XCTAssertNil(p.clip(clip.id)?.censors)
    }

    func testAtomicAndReversed() throws {
        var (p, video, _, _, _, _) = makeProject()
        var clip = Clip(mediaID: video, start: s(1), duration: s(4))
        clip.reversed = true
        p.tracks[0].clips = [clip]
        p.tracks[0].locked = true
        let files = [video: everySecond(video, ["secret", "secret"])]
        let hit = try XCTUnwrap(p.censorHits(files, cleanup: rules).first)
        let before = p
        XCTAssertThrowsError(try p.autoCensor(files, choices: [hit.id: .mute], cleanup: rules, pitch: 880, level: 1))
        XCTAssertEqual(p, before)
        p.tracks[0].locked = false
        try p.autoCensor(files, choices: [hit.id: .mute], cleanup: rules, pitch: 880, level: 1)
        let edit = try XCTUnwrap(p.clip(clip.id)?.censors?.first)
        XCTAssertEqual(edit.interval(in: clip), hit.range)
        XCTAssertEqual(edit.gains(elapsed: 0.2, duration: 0.5).tone, 0)
        XCTAssertEqual(edit.gains(elapsed: 0.2, duration: 0.5).original, 0)
    }
}

extension AutoCensorTests {
    func testConfirmedRouteOverridesHeuristicAndPreservesOtherMergedEdits() throws {
        var (p, game, video, _) = makeGameProject()
        _ = try p.insert(media: game, inTrack: video, at: .zero, streams: .merged)
        var files = [game: everySecond(game, ["secret"])]
        let hit = try XCTUnwrap(p.censorHits(files, cleanup: rules).first)
        let clip = try XCTUnwrap(p.clip(hit.clipID))
        let route = [game: [2, 0]]
        XCTAssertEqual(p.censorStreams(clip, sourceStreams: [UUID(): [2]]), [1])
        XCTAssertEqual(p.censorStreams(clip, sourceStreams: route), [0, 2])
        try p.autoCensor(files, choices: [hit.id: .mute], cleanup: rules, pitch: 880, level: 1)
        let untouched = try XCTUnwrap(p.clip(hit.clipID)?.censors)
        try p.autoCensor(files, choices: [hit.id: .bleep], cleanup: rules, pitch: 880, level: 1,
                         sourceStreams: route)
        let edits = try XCTUnwrap(p.clip(hit.clipID)?.censors)
        XCTAssertEqual(edits.filter { $0.stream == 1 }, untouched)
        XCTAssertEqual(edits.filter { $0.sound == .bleep }.map(\.stream), [0, 2])

        files[game]?.words[0].text = "allowed"
        let previous = p.previousCensors(files, cleanup: rules, sourceStreams: route)
        XCTAssertEqual(Set(previous.map(\.stream)), [0, 2])
        let old = try XCTUnwrap(p.previousCensors(files, cleanup: rules).first)
        let before = p
        XCTAssertThrowsError(try p.autoCensor(files, choices: [:], cleanup: rules, pitch: 880, level: 1,
                                              removing: [old], sourceStreams: route))
        XCTAssertEqual(p, before)
        try p.autoCensor(files, choices: [:], cleanup: rules, pitch: 880, level: 1,
                         removing: Set(previous), sourceStreams: route)
        XCTAssertEqual(p.clip(hit.clipID)?.censors, untouched)
    }

    func testConfirmedRouteLimitsSeparateClipsToSelectedMicrophone() throws {
        var (p, game, video, _) = makeGameProject()
        _ = try p.insert(media: game, inTrack: video, at: .zero, streams: .separate)
        let files = [game: everySecond(game, ["secret"])]
        let route = [game: [2]]
        let defaultHit = try XCTUnwrap(p.censorHits(files, cleanup: rules).first)
        XCTAssertTrue(p.censorHits(files, cleanup: rules, clipID: defaultHit.clipID, sourceStreams: route).isEmpty)
        let hits = p.censorHits(files, cleanup: rules, sourceStreams: route)
        XCTAssertEqual(hits.count, 1)
        let hit = try XCTUnwrap(hits.first)
        XCTAssertEqual(p.clip(hit.clipID)?.audioStreamIndex, 2)
        let pcm = WordCensor.encode([0, 0.25, 0.5], reverse: true)
        try p.autoCensor(files, choices: [hit.id: .reverse], cleanup: rules, pitch: 880, level: 1,
                         replacements: [hit.id: [2: pcm]], sourceStreams: route)
        XCTAssertEqual(p.clip(hit.clipID)?.censors?.first?.replacement, pcm)
        XCTAssertTrue(p.tracks.flatMap(\.clips).filter { $0.id != hit.clipID }.allSatisfy { $0.censors == nil })
    }

    func testInvalidConfirmedRouteNeverFallsBackToLikelyVoice() throws {
        var (p, game, video, _) = makeGameProject()
        _ = try p.insert(media: game, inTrack: video, at: .zero, streams: .merged)
        let files = [game: everySecond(game, ["secret"])]
        let hit = try XCTUnwrap(p.censorHits(files, cleanup: rules).first)
        let clip = try XCTUnwrap(p.clip(hit.clipID))
        let before = p
        let invalid: [[Int]] = [[], [1, 1], [1, -1], [1, 3]]
        for indices in invalid {
            let route = [game: indices]
            XCTAssertEqual(p.censorStreams(clip, sourceStreams: route), [])
            XCTAssertTrue(p.censorHits(files, cleanup: rules, sourceStreams: route).isEmpty)
            XCTAssertThrowsError(try p.autoCensor(files, choices: [hit.id: .bleep], cleanup: rules,
                                                  pitch: 880, level: 1, sourceStreams: route))
            XCTAssertEqual(p, before)
        }
    }
}
