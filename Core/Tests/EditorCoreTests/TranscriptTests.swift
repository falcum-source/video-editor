import XCTest
@testable import EditorCore

/// A transcript of the test video (10 s): one word a second, each 0.5 s long ("w0" at 0 s … "w9" at 9 s).
func everySecond(_ media: UUID, _ words: [String]? = nil) -> Transcript {
    let texts = words ?? (0..<10).map { "w\($0)" }
    return Transcript(mediaID: media, locale: "en-US", words: texts.enumerated().map {
        TranscriptWord(text: $1, start: s(Double($0)), duration: s(0.5), confidence: 0.9)
    })
}

final class TranscriptTests: XCTestCase {
    func testManuallyClearedSpeakerSurvivesReopening() throws {
        var t = everySecond(UUID())
        XCTAssertNil(Transcript.decode(try t.encoded())?.words[0].speakerCleared)
        t.words[0].speakerCleared = true
        XCTAssertEqual(Transcript.decode(try t.encoded())?.words[0].speakerCleared, true)
    }

    // MARK: Mapping

    func testWordsFollowTheClipsSourceRange() throws {
        var (p, video, _, _, v1, _) = makeProject()
        // The file from 2 s to 7 s, placed at 10 s.
        p.tracks[0].clips = [Clip(mediaID: video, start: s(10), duration: s(5), sourceStart: s(2))]
        _ = v1
        let words = p.timelineWords([video: everySecond(video)])
        XCTAssertEqual(words.map(\.text), ["w2", "w3", "w4", "w5", "w6"])
        XCTAssertEqual(words[0].range, TimeRange(start: s(10), duration: s(0.5)))
        XCTAssertEqual(words[1].start, s(11))
        XCTAssertEqual(words.map(\.index), [2, 3, 4, 5, 6])
        // A word at least half inside counts; less than half doesn't.
        p.tracks[0].clips[0].sourceStart = s(2.3)   // w2 is 2.0–2.5: 0.2 of 0.5 inside
        XCTAssertEqual(p.timelineWords([video: everySecond(video)]).first?.text, "w3")
        p.tracks[0].clips[0].sourceStart = s(2.2)   // 0.3 inside: counts, clipped to the clip's start
        let first = p.timelineWords([video: everySecond(video)])[0]
        XCTAssertEqual(first.text, "w2")
        XCTAssertEqual(first.range, TimeRange(start: s(10), duration: s(0.3)))
    }

    func testSpeedReverseAndRampMapThroughTheClipsTiming() throws {
        var (p, video, _, _, _, _) = makeProject()
        var fast = Clip(mediaID: video, start: s(1), duration: s(2), sourceStart: s(4))
        fast.speed = 2   // plays 4–8 s of the file in 2 s
        p.tracks[0].clips = [fast]
        var words = p.timelineWords([video: everySecond(video)])
        XCTAssertEqual(words.map(\.text), ["w4", "w5", "w6", "w7"])
        XCTAssertEqual(words[1].range, TimeRange(start: s(1.5), duration: s(0.25)))

        p.tracks[0].clips[0].reversed = true
        words = p.timelineWords([video: everySecond(video)])
        // Backwards: w7 is heard first. Its end (7.5 s) shows 0.25 s into the clip.
        XCTAssertEqual(words.map(\.text), ["w7", "w6", "w5", "w4"])
        XCTAssertEqual(words[0].range, TimeRange(start: s(1.25), end: s(1.5)))

        var ramped = Clip(mediaID: video, start: s(0), duration: s(4), sourceStart: s(1))
        ramped.speedRamp = [SpeedKey(time: .zero, speed: 1), SpeedKey(time: s(4), speed: 2)]
        p.tracks[0].clips = [ramped]
        let clip = p.tracks[0].clips[0]
        words = p.timelineWords([video: everySecond(video)])
        XCTAssertFalse(words.isEmpty)
        for w in words {
            let source = everySecond(video).words[w.index]
            XCTAssertEqual(w.start, clip.timelineTime(atSource: max(source.start, clip.sourceStart)))
        }
        // Each later word comes sooner after the last, as the clip speeds up.
        let gaps = zip(words, words.dropFirst()).map { ($1.start - $0.start).flicks }
        XCTAssertEqual(gaps, gaps.sorted(by: >))

        // A freeze frame is silent.
        p.tracks[0].clips[0].freeze = true
        p.tracks[0].clips[0].speedRamp = nil
        XCTAssertEqual(p.timelineWords([video: everySecond(video)]), [])
    }

    func testLinkedPictureAndSoundGiveTheirWordsOnce() throws {
        let (p, ids, sounds) = strip([(0, 4, 0), (4, 3, 6)])
        let video = p.tracks[0].clips[0].mediaID
        let words = p.timelineWords([video: everySecond(video)])
        XCTAssertEqual(words.map(\.text), ["w0", "w1", "w2", "w3", "w6", "w7", "w8"])
        XCTAssertTrue(words.allSatisfy { sounds.contains($0.clipID) })
        XCTAssertEqual(words[4].start, s(4))
        // Unlinked, the picture is silenced and gives nothing: its sound clip still does.
        var q = p
        try q.unlink(ids[0])
        XCTAssertEqual(q.timelineWords([video: everySecond(video)]).count, 7)
        // A muted track is left out only when asked for what is heard.
        q.tracks[1].muted = true
        XCTAssertEqual(q.timelineWords([video: everySecond(video)]).count, 7)
        XCTAssertEqual(q.timelineWords([video: everySecond(video)], audibleOnly: true).count, 0)
        XCTAssertEqual(p.untranscribedMedia([:]), [video])
        XCTAssertEqual(p.untranscribedMedia([video: everySecond(video)]), [])
    }

    func testTimelineRangeIsOnWholeFrames() throws {
        var (p, video, _, _, _, _) = makeProject()
        p.tracks[0].clips = [Clip(mediaID: video, start: .zero, duration: s(10))]
        let t = Transcript(mediaID: video, locale: "en", words: [
            TranscriptWord(text: "a", start: s(1.01), duration: s(0.3)),
            TranscriptWord(text: "b", start: s(1.5), duration: s(0.22)),
        ])
        let words = p.timelineWords([video: t])
        let r = try XCTUnwrap(p.timelineRange(of: words, 0...1))
        XCTAssertEqual(r.start, FrameRate.fps30.time(ofFrame: 30))
        XCTAssertEqual(r.end, FrameRate.fps30.time(ofFrame: 52))   // 1.72 s rounds up to frame 52
        XCTAssertNil(p.timelineRange(of: words, 1...2))
        XCTAssertEqual(t.sourceRange(words: 1...1, frameRate: .fps30), TimeRange(start: s(1.5), end: FrameRate.fps30.time(ofFrame: 52)))
        XCTAssertEqual(t.sourceRange(words: 0...1, frameRate: .fps30, mediaLength: s(1.6))?.end, s(1.6))
    }

    // MARK: Deleting and lifting words

    func testDeletingWordsRipplesEveryTrackAndKeepsLinks() throws {
        var (p, _, sounds) = strip([(0, 10, 0)])
        let video = p.tracks[0].clips[0].mediaID
        // Music on a second audio track ripples along.
        let music = p.media[1].id
        let a2 = p.addTrack(.audio)
        try p.tracks[p.trackIndex(a2)].clips.append(Clip(mediaID: music, start: .zero, duration: s(12)))
        let words = p.timelineWords([video: everySecond(video)])
        XCTAssertEqual(words.count, 10)
        // w3 and w4: 3.0–4.5 s.
        let range = try XCTUnwrap(p.timelineRange(of: words, 3...4))
        let removed = try p.extract(ranges: [range])
        XCTAssertEqual(removed, [TimeRange(start: s(3), end: s(4.5))])
        XCTAssertEqual(p.tracks[0].clips.map(\.range), [TimeRange(start: .zero, end: s(3)), TimeRange(start: s(3), end: s(8.5))])
        XCTAssertEqual(p.tracks[1].clips.map(\.range), p.tracks[0].clips.map(\.range))
        XCTAssertEqual(p.tracks[0].clips[1].sourceStart, s(4.5))
        XCTAssertEqual(p.tracks[2].clips.map(\.range), [TimeRange(start: .zero, end: s(3)), TimeRange(start: s(3), end: s(10.5))])
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(p.linkedClips(of: p.tracks[0].clips[1].id).count, 2)
        // The words that are left: w3 and w4 are gone, w5 now plays at 3.5 s.
        let after = p.timelineWords([video: everySecond(video)])
        XCTAssertEqual(after.map(\.text), ["w0", "w1", "w2", "w5", "w6", "w7", "w8", "w9"])
        XCTAssertEqual(after[3].start, s(3.5))
        XCTAssertEqual(Project.timeAfterCuts(s(5), removed), s(3.5))
        XCTAssertEqual(Project.timeAfterCuts(s(3.5), removed), s(3))
        XCTAssertEqual(Project.timeAfterCuts(s(1), removed), s(1))
        _ = sounds
    }

    func testSeveralRangesAreMergedAndCutFromTheLast() throws {
        var (p, _, _) = strip([(0, 10, 0)])
        let rate = p.settings.frameRate
        let ranges = [TimeRange(start: s(6), end: s(7)), TimeRange(start: s(1), end: s(2)),
                      TimeRange(start: s(1.5), end: s(2.5)), TimeRange(start: s(9), duration: .zero)]
        XCTAssertEqual(p.normalizedCuts(ranges), [TimeRange(start: s(1), end: s(2.5)), TimeRange(start: s(6), end: s(7))])
        let removed = try p.extract(ranges: ranges)
        XCTAssertEqual(removed.count, 2)
        XCTAssertEqual(p.tracks[0].clips.map(\.range), [
            TimeRange(start: .zero, end: s(1)), TimeRange(start: s(1), end: s(4.5)), TimeRange(start: s(4.5), end: s(7.5)),
        ])
        XCTAssertEqual(p.tracks[0].clips.map(\.sourceStart), [.zero, s(2.5), s(7)])
        XCTAssertEqual(p.duration, s(7.5))
        XCTAssertEqual(p.problems(), [])
        XCTAssertThrowsError(try p.extract(ranges: [])) { XCTAssertEqual($0 as? EditError, .outOfRange) }
        _ = rate
    }

    func testLiftingWordsLeavesAGapAndNtscFramesHold() throws {
        var (p, _, _) = strip([(0, 9, 0)], rate: .ntsc30)
        let video = p.tracks[0].clips[0].mediaID
        let words = p.timelineWords([video: everySecond(video)])
        let range = try XCTUnwrap(p.timelineRange(of: words, 2...2))
        try p.lift(ranges: [range])
        XCTAssertEqual(p.tracks[0].clips.count, 2)
        XCTAssertEqual(p.tracks[0].clips[1].end, p.tracks[1].clips[1].end)
        XCTAssertEqual(p.duration, FrameRate.ntsc30.snap(s(9)))
        XCTAssertEqual(p.problems(), [])
    }

    func testDeleteRefusesALockedLinkedTrack() throws {
        var (p, _, _) = strip([(0, 10, 0)])
        p.tracks[1].locked = true
        let before = p
        XCTAssertThrowsError(try p.extract(ranges: [TimeRange(start: s(1), end: s(2))], tracks: [p.tracks[0].id])) {
            XCTAssertEqual($0 as? EditError, .trackLocked)
        }
        XCTAssertEqual(p, before)
    }

    // MARK: Inserting words from a source transcript

    func testInsertingSourceWordsIsAThreePointEdit() throws {
        var (p, _, _) = strip([(0, 4, 0)])
        let video = p.tracks[0].clips[0].mediaID
        p.setOutPoint(s(3))
        try p.setSourceIn(video, s(8))
        let t = everySecond(video)
        let range = try XCTUnwrap(t.sourceRange(words: 5...6, frameRate: p.settings.frameRate))
        XCTAssertEqual(range, TimeRange(start: s(5), end: s(6.5)))
        let placed = try p.insertSourceRange(media: video, range: range, at: s(2), videoTrack: p.tracks[0].id,
                                             audioTrack: p.tracks[1].id)
        XCTAssertEqual(placed.count, 2)
        XCTAssertEqual(placed[0].range, TimeRange(start: s(2), duration: s(1.5)))
        XCTAssertEqual(placed[0].sourceStart, s(5))
        XCTAssertEqual(placed[0].linkID, placed[1].linkID)
        // The rest moved later; the clip it fell in was cut.
        XCTAssertEqual(p.tracks[0].clips.map(\.range), [TimeRange(start: .zero, end: s(2)), TimeRange(start: s(2), end: s(3.5)),
                                                        TimeRange(start: s(3.5), end: s(5.5))])
        // Marks as they were.
        XCTAssertEqual(p.outPoint, s(3))
        XCTAssertEqual(p.sourceMarks(of: video)?.inPoint, s(8))
        XCTAssertNil(p.sourceMarks(of: video)?.outPoint)
        XCTAssertEqual(p.problems(), [])
        XCTAssertThrowsError(try p.insertSourceRange(media: video, range: TimeRange(start: s(10), end: s(12)), at: .zero,
                                                     videoTrack: p.tracks[0].id, audioTrack: nil))
    }

    // MARK: Fillers and pauses

    func testFindsFillersPhrasesAndPauses() throws {
        var (p, video, _, _, _, _) = makeProject()
        p.tracks[0].clips = [Clip(mediaID: video, start: .zero, duration: s(10))]
        func w(_ text: String, _ a: Double, _ b: Double) -> TranscriptWord { TranscriptWord(text: text, start: s(a), duration: s(b - a)) }
        let t = Transcript(mediaID: video, locale: "en-GB", words: [
            w("So,", 0, 0.4), w("Um,", 0.5, 0.8), w("I", 0.9, 1.0), w("think", 1.0, 1.3), w("you", 1.4, 1.5),
            w("know", 1.5, 1.8), w("it", 4.0, 4.2), w("works.", 4.2, 4.6), w("UH", 4.7, 4.9), w("yes", 5.0, 5.3),
        ])
        let words = p.timelineWords([video: t])
        var settings = FillerSettings(language: "en-GB")
        let cuts = p.findFillers(in: words, settings: settings)
        XCTAssertEqual(cuts.map(\.reason), [.filler, .filler, .pause, .filler])
        XCTAssertEqual(cuts.map(\.text), ["Um,", "you know", "", "UH"])
        XCTAssertEqual(cuts[1].words, 4...5)
        // The pause 1.8–4.0 s, less 0.125 s each side, inwards to frames.
        let rate = p.settings.frameRate
        XCTAssertEqual(cuts[2].range, TimeRange(start: rate.ceil(s(1.925)), end: rate.floor(s(3.875))))
        // A filler is cut on frames without biting into its neighbours.
        XCTAssertGreaterThanOrEqual(cuts[0].range.start, s(0.4))
        XCTAssertLessThanOrEqual(cuts[0].range.end, s(0.9))
        XCTAssertTrue(cuts.allSatisfy { $0.range.start == rate.snap($0.range.start) && $0.range.end == rate.snap($0.range.end) })

        // Only where it is also quiet.
        let quiet = [TimeRange(start: s(2.5), end: s(4))]
        let quietCuts = p.findFillers(in: words, settings: settings, quiet: quiet).filter { $0.reason == .pause }
        XCTAssertEqual(quietCuts.map(\.range), [TimeRange(start: rate.ceil(s(2.625)), end: rate.floor(s(3.875)))])

        settings.removePauses = false
        XCTAssertEqual(p.findFillers(in: words, settings: settings).count, 3)
        settings.fillers["en"] = ["so"]
        XCTAssertEqual(p.findFillers(in: words, settings: settings).map(\.text), ["So,"])
        settings.language = "xx"
        XCTAssertEqual(p.findFillers(in: words, settings: settings), [])

        // Applied as one edit, they come out together.
        let all = p.findFillers(in: words, settings: FillerSettings())
        try p.extract(ranges: all.map(\.range))
        let left = p.timelineWords([video: t]).map(\.text)
        XCTAssertEqual(left, ["So,", "I", "think", "it", "works.", "yes"])
        XCTAssertEqual(p.problems(), [])
    }

    func testQuietStretchesFromTheWaveformAndOnTheTimeline() throws {
        // 1 s loud, 1.5 s silent, 1 s loud at 1000 samples a second, 10 samples a value.
        var builder = WaveformBuilder(sampleRate: 1000, channels: 1, samplesPerPeak: 10)
        builder.append([Float](repeating: 0.5, count: 1000) + [Float](repeating: 0.001, count: 1500)
                       + [Float](repeating: 0.5, count: 1000))
        let wave = builder.finish()
        let quiet = wave.quietStretches(below: 0.03, minLength: s(1))
        XCTAssertEqual(quiet, [TimeRange(start: s(1), end: s(2.5))])
        XCTAssertEqual(wave.quietStretches(below: 0.03, minLength: s(2)), [])

        var (p, video, _, _, _, _) = makeProject()
        // The file from 0.5 s, placed at 3 s: its quiet 1–2.5 s plays at 3.5–5 s.
        p.tracks[0].clips = [Clip(mediaID: video, start: s(3), duration: s(4), sourceStart: s(0.5))]
        XCTAssertEqual(p.timelineRanges(ofMedia: video, quiet), [TimeRange(start: s(3.5), end: s(5))])
        // Quiet on the timeline: before the clip, its quiet part, and nothing after (it ends the timeline).
        XCTAssertEqual(p.quietTimeline([video: quiet]), [TimeRange(start: .zero, end: s(3)), TimeRange(start: s(3.5), end: s(5))])
        // Without any words, the quiet stretches are the pauses.
        let cuts = p.findFillers(in: [], settings: FillerSettings(keepPause: .zero), quiet: p.quietTimeline([video: quiet]))
        XCTAssertEqual(cuts.map(\.range), [TimeRange(start: .zero, end: s(3)), TimeRange(start: s(3.5), end: s(5))])
    }

    // MARK: Search

    func testSearchFindsWordsAndPhrases() throws {
        XCTAssertEqual(TranscriptSearch.token("Don't,"), "dont")
        XCTAssertEqual(TranscriptSearch.token("Café!"), "cafe")
        let words = ["Hello,", "world.", "The", "Café", "is", "open;", "hello", "World!"]
        XCTAssertEqual(TranscriptSearch.matches("hello world", in: words), [0...1, 6...7])
        XCTAssertEqual(TranscriptSearch.matches("cafe", in: words), [3...3])
        XCTAssertEqual(TranscriptSearch.matches("pen", in: words), [5...5])
        XCTAssertEqual(TranscriptSearch.matches("  ", in: words), [])
        XCTAssertEqual(TranscriptSearch.matches("is open the", in: words), [])

        var (p, video, _, _, _, _) = makeProject()
        p.tracks[0].clips = [Clip(mediaID: video, start: s(1), duration: s(9))]
        let t = everySecond(video, ["a", "b", "c", "a", "b", "x", "y", "z", "a", "b"])
        let found = p.searchTranscript("A B", in: p.timelineWords([video: t]))
        // The file's 0–9 s plays at 1–10 s: its last "a b" (9–10 s of the file) is cut off.
        XCTAssertEqual(found, [TimeRange(start: s(1), end: s(2.5)), TimeRange(start: s(4), end: s(5.5))])
    }

    // MARK: Saving

    func testTranscriptsSaveAndOpenWithMissingFields() throws {
        let id = UUID()
        var t = everySecond(id)
        t.words[1].speaker = 1
        t.speakers = ["Ann", "Bob"]
        let back = try XCTUnwrap(Transcript.decode(t.encoded()))
        XCTAssertEqual(back, t)
        let bare = #"{"mediaID":"\#(id.uuidString)","words":[{"text":"hi","start":0},{"start":5}]}"#
        let old = try XCTUnwrap(Transcript.decode(Data(bare.utf8)))
        XCTAssertEqual(old.words.map(\.text), ["hi"])
        XCTAssertEqual(old.words[0].duration, .zero)
        XCTAssertEqual(old.words[0].confidence, 0)
        XCTAssertNil(Transcript.decode(Data(#"{"format":99,"mediaID":"\#(id.uuidString)"}"#.utf8)))
        XCTAssertNil(Transcript.decode(Data("nonsense".utf8)))
        XCTAssertEqual(t.turns.map(\.words), [0...0, 1...1, 2...9])
        XCTAssertEqual(Transcript(mediaID: id, locale: "en", heard: [TranscribedWord(text: "x", start: s(1), duration: s(1))]).words.count, 1)
        let settings = try JSONDecoder().decode(FillerSettings.self, from: Data(#"{"minPause":0}"#.utf8))
        XCTAssertEqual(settings.minPause, .zero)
        XCTAssertEqual(settings.language, "en")
    }
}

/// Random text-based edits and graphics for the random-edit test (EditTests.swift, cases 55…58).
enum TextEdits {
    static func random<R: RandomNumberGenerator>(_ p: inout Project, clip: Clip?, time: Time, media: [UUID],
                                                 dice: inout R) throws {
        // Every file with a word every half second, so the words fall all over the timeline.
        var transcripts: [UUID: Transcript] = [:]
        for item in p.media where item.kind == .video || item.kind == .audio {
            let count = Int(item.duration.seconds * 2)
            transcripts[item.id] = Transcript(mediaID: item.id, locale: "en", words: (0..<count).map {
                TranscriptWord(text: ["um", "so", "hello", "you", "know"][$0 % 5], start: Time(seconds: Double($0) / 2),
                               duration: Time(seconds: 0.3))
            })
        }
        let words = p.timelineWords(transcripts)
        func someWords() -> ClosedRange<Int>? {
            guard !words.isEmpty else { return nil }
            let a = Int.random(in: 0..<words.count, using: &dice)
            return a...min(words.count - 1, a + Int.random(in: 0..<4, using: &dice))
        }
        let tracks: [UUID]? = Bool.random(using: &dice) ? nil : [p.tracks.randomElement(using: &dice)!.id]
        switch Int.random(in: 0..<4, using: &dice) {
        case 0:
            // Delete or lift a run of words, or everything "remove fillers" finds.
            if Bool.random(using: &dice) {
                let cuts = p.findFillers(in: words, settings: FillerSettings(minPause: Time(seconds: Double.random(in: 0.1...2, using: &dice))))
                try p.extract(ranges: cuts.map(\.range), tracks: tracks)
            } else if let run = someWords(), let range = p.timelineRange(of: words, run) {
                if Bool.random(using: &dice) { try p.extract(ranges: [range], tracks: tracks) } else { try p.lift(ranges: [range], tracks: tracks) }
            } else {
                try p.extract(ranges: [TimeRange(start: time, duration: Time(seconds: Double.random(in: -1...3, using: &dice)))], tracks: tracks)
            }
        case 1:
            // Words of a file put on the timeline.
            let item = media.randomElement(using: &dice)!
            guard let t = transcripts[item], !t.words.isEmpty else {
                _ = try p.insertSourceRange(media: item, range: TimeRange(start: .zero, duration: Time(seconds: 1)), at: time,
                                            videoTrack: p.videoTracks.randomElement(using: &dice)?.id, audioTrack: nil)
                return
            }
            let a = Int.random(in: 0..<t.words.count, using: &dice)
            let b = min(t.words.count - 1, a + Int.random(in: 0..<6, using: &dice))
            guard let range = t.sourceRange(words: a...b, frameRate: p.settings.frameRate) else { return }
            _ = try p.insertSourceRange(media: item, range: range, mode: Bool.random(using: &dice) ? .insert : .overwrite,
                                        at: time, videoTrack: p.videoTracks.randomElement(using: &dice)?.id,
                                        audioTrack: Bool.random(using: &dice) ? p.audioTracks.randomElement(using: &dice)?.id : nil)
        case 2:
            // A template, maybe nested.
            let template = GraphicTemplate.allCases.randomElement(using: &dice)!
            let length: Time? = Bool.random(using: &dice) ? nil : Time(seconds: Double.random(in: -1...6, using: &dice))
            _ = try p.addTemplate(template, at: time, duration: length, nest: Int.random(in: 0..<4, using: &dice) == 0)
        default:
            // A shape, or a change to one.
            if let clip, let shape = clip.graphic?.shapes.randomElement(using: &dice) {
                let parameter = GraphicParameter.allCases.randomElement(using: &dice)!
                if Bool.random(using: &dice) {
                    try p.setShapeKeyframing(Bool.random(using: &dice), parameter: parameter, of: shape.id, in: clip.id, at: time)
                } else {
                    try p.setShapeParameter(parameter, of: shape.id, in: clip.id, to: Double.random(in: -5...5, using: &dice),
                                            at: Bool.random(using: &dice) ? time : nil)
                }
            } else {
                let track = p.tracks.randomElement(using: &dice)!
                _ = try p.insertGraphic(.shape(ShapeKind.allCases.randomElement(using: &dice)!), inTrack: track.id, at: time,
                                        duration: Time(seconds: Double.random(in: -1...6, using: &dice)),
                                        mode: [PlaceMode.nearestFree, .ripple, .overwrite].randomElement(using: &dice)!)
            }
        }
    }
}
