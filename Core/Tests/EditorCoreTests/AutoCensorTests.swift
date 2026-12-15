import XCTest
@testable import EditorCore

final class AutoCensorTests: XCTestCase {
    let rules = CaptionCleanup(profanity: .mask, extraProfanity: ["secret", "pass"], allowedWords: ["pass"])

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
