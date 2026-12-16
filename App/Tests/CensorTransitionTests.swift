import EditorCore
import XCTest
@testable import Editor

final class CensorTransitionTests: XCTestCase {
    private func seconds(_ value: Double) -> Time { Time(seconds: value) }

    func testBleepCoversPlayedHandlesAndOnlyReviewedCaptionsAreStarred() throws {
        var project = Project(name: "Crossfade")
        let item = MediaItem(name: "Interview", kind: .audio, fileName: "mic.wav", duration: seconds(5), hasAudio: true)
        project.media = [item]
        let clip = Clip(mediaID: item.id, start: seconds(1), duration: seconds(2), sourceStart: seconds(1))
        let audio = try XCTUnwrap(project.tracks.firstIndex { $0.kind == .audio })
        project.tracks[audio].clips = [clip]
        let words = [0.8, 1.7, 2.6].map { TranscriptWord(text: "secret", start: seconds($0), duration: seconds(0.6)) }
        let files = [item.id: Transcript(mediaID: item.id, locale: "en", words: words)]
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let hits = project.censorHits(files, cleanup: cleanup, clipID: clip.id)
        XCTAssertEqual(hits.count, 3)
        guard hits.count == 3 else { return }
        let first = hits[0], last = hits[2]
        let line = TimedCaption(text: "secret secret secret", range: clip.range, words: Project.captionWords(hits))
        let track = try project.addCaptions(timed: [line])
        try project.autoCensor(files, choices: [first.id: .bleep, last.id: .bleep],
                               cleanup: cleanup, pitch: 880, level: 0.2)
        XCTAssertEqual(project.track(track)?.clips.first?.title?.text, "s***** secret s*****")
        var edited = try XCTUnwrap(project.clip(clip.id))
        for reversed in [false, true] {
            edited.reversed = reversed
            var plain = AudioLaneProgram()
            plain.add(edited)
            XCTAssertEqual(plain.pieces.first?.censors.map(\.range), [first.range, last.range])
            var overlap = AudioLaneProgram()
            overlap.add(edited, before: seconds(0.1), after: seconds(0.4))
            let edits = try XCTUnwrap(overlap.pieces.first?.censors)
            XCTAssertEqual(edits.map(\.range), [TimeRange(start: seconds(0.9), end: seconds(1.4)),
                                                 TimeRange(start: seconds(2.6), end: seconds(3.2))])
            XCTAssertEqual(edits.first?.edit.source, reversed ? words[2].range : words[0].range)
            XCTAssertEqual(edits.map(\.edit.sound), [.bleep, .bleep])
        }
    }

    private func render(_ project: Project, from start: Time, frames: Int) -> [Float] {
        var lane = AudioLaneProgram()
        for clip in project.audioTracks[0].clips { lane.add(clip) }
        return render(lane, from: start, frames: frames)
    }

    private func render(_ lane: AudioLaneProgram, from start: Time, frames: Int) -> [Float] {
        let format = AudioFormat(sampleRate: 48_000, channels: 1, maxFrames: frames)
        let renderer = AudioLaneRenderer(lane, format: format)
        // A constant full-level input makes even one leaked sample visible.
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        defer { samples.deallocate() }
        samples.initialize(repeating: 1, count: frames)
        renderer.render([samples], count: 1, frames: frames, start: start,
                        flicksPerSample: Double(Time.perSecond) / format.sampleRate)
        return Array(UnsafeBufferPointer(start: samples, count: frames))
    }

    func testMutedMicFollowsInsertedSpeedRampAfterReversingAndReopening() throws {
        for rate in [FrameRate.fps24, .ntsc30, .fps60] {
            var p = Project(name: "Ramped recording")
            p.settings.frameRate = rate
            var mic = MediaItem(name: "Audio", kind: .audio, fileName: "mic.mov", duration: seconds(4), hasAudio: true)
            mic.audioStreams = [MediaAudioStream(index: 0, name: "Game"), MediaAudioStream(index: 1, name: "Mic")]
            p.media = [mic]
            let id = try p.insert(media: mic.id, inTrack: p.audioTracks[0].id, at: .zero, streams: .merged).id
            let word = TranscriptWord(text: "secret", start: seconds(1.02), duration: seconds(0.4))
            let files = [mic.id: Transcript(mediaID: mic.id, locale: "en", words: [word])]
            let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
            let routes = [mic.id: [1]]
            let hit = try XCTUnwrap(p.censorHits(files, cleanup: cleanup, sourceStreams: routes).first)
            try p.autoCensor(files, choices: [hit.id: .mute], cleanup: cleanup, pitch: 880, level: 0.5,
                             sourceStreams: routes)
            try p.setSpeedRamp(id, [SpeedKey(time: .zero, speed: 1), SpeedKey(time: seconds(1), speed: 0.1),
                                    SpeedKey(time: seconds(1.15), speed: 4), SpeedKey(time: seconds(2), speed: 1)])
            for reversed in [false, true] {
                try p.setReversed(id, reversed)
                let reopened = try ProjectFile.decode(ProjectFile.encode(p))
                let clip = try XCTUnwrap(reopened.clip(id))
                let step = Time(flicks: rate.frame.flicks * TimeRemapRenderer.stepFrames)
                let ramp = try XCTUnwrap(AudioRampMap(clip, before: .zero, after: .zero, mediaLength: mic.duration,
                                                      hold: PictureHold(), step: step))
                // Independent of the lane lookup, project the endpoints by
                // linear interpolation in the actual composition stretches.
                func played(_ source: Time) throws -> Time {
                    let position = reversed ? mic.duration - source : source
                    let piece = try XCTUnwrap(ramp.pieces.first { $0.source.contains(position) })
                    let factor = piece.timeline.duration.seconds / piece.source.duration.seconds
                    return piece.timeline.start + (position - piece.source.start).scaled(by: factor)
                }
                let start = try played(reversed ? word.end : word.start)
                let end = try played(reversed ? word.start : word.end)
                if rate == .fps24, !reversed {
                    XCTAssertGreaterThan(clip.timelineTime(atSource: word.start) - start, seconds(0.020))
                }
                for stream in [0, 1] {
                    var lane = AudioLaneProgram()
                    lane.add(clip, boost: 1, stream: stream, into: nil, outOf: nil, ramp: ramp)
                    // Inspect the two ends just inside the normal 3 ms edge fades.
                    for probe in [start + seconds(0.004), end - seconds(0.006)] {
                        let samples = render(lane, from: probe, frames: 72)
                        XCTAssertTrue(samples.allSatisfy { $0 == (stream == 1 ? 0 : 1) }, "\(rate), reverse \(reversed)")
                    }
                    for probe in [start - seconds(0.004), end + seconds(0.004)] {
                        XCTAssertTrue(render(lane, from: probe, frames: 72).allSatisfy { $0 == 1 })
                    }
                }
            }
        }
    }

    func testCensorAfterSplitCannotLeakThroughOtherLaneOfCrossfade() throws {
        var p = Project(name: "Cut before censoring")
        var mic = MediaItem(name: "Mic", kind: .audio, fileName: "mic.wav", duration: seconds(4), hasAudio: true)
        mic.audioStreams = [MediaAudioStream(index: 0, name: "Game"), MediaAudioStream(index: 1, name: "Mic")]
        p.media = [mic]
        let id = try p.insert(media: mic.id, inTrack: p.audioTracks[0].id, at: .zero, streams: .merged).id
        let split = try p.split(id, at: seconds(2))
        let words = [1.7, 2.1].map { TranscriptWord(text: "secret", start: seconds($0), duration: seconds(0.2)) }
        let files = [mic.id: Transcript(mediaID: mic.id, locale: "en", words: words)]
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let routes = [mic.id: [1]]
        let hits = p.censorHits(files, cleanup: cleanup, sourceStreams: routes)
        XCTAssertEqual(hits.count, 2)
        try p.autoCensor(files, choices: Dictionary(uniqueKeysWithValues: hits.map { ($0.id, .mute) }),
                         cleanup: cleanup, pitch: 880, level: 0.5, sourceStreams: routes)
        try p.setTransition(split.right, Transition(kind: .crossDissolve, duration: seconds(1)))
        let join = try XCTUnwrap(p.playedTransitions(trackIndex: 1).first)
        let leftRamp = join.outgoing.loudness(fall: join.window)
        let rightRamp = join.incoming.loudness(rise: join.window)
        for stream in [0, 1] {
            var left = AudioLaneProgram(), right = AudioLaneProgram()
            left.add(join.outgoing, boost: 1, stream: stream, into: nil, outOf: join, envelope: leftRamp)
            right.add(join.incoming, boost: 1, stream: stream, into: join, outOf: nil, envelope: rightRamp)
            if stream == 1 {
                XCTAssertEqual(left.pieces.first?.envelope, leftRamp)
                XCTAssertEqual(right.pieces.first?.envelope, rightRamp)
            }
            for lane in [left, right] {
                for time in [1.8, 2.2] {
                    let samples = render(lane, from: seconds(time), frames: 480)
                    XCTAssertTrue(samples.allSatisfy { $0 == (stream == 1 ? 0 : 1) }, "Track \(stream) at \(time)")
                }
                XCTAssertTrue(render(lane, from: seconds(1.95), frames: 480).allSatisfy { $0 == 1 })
            }
        }
        var unrelated = join.incoming
        unrelated.mediaID = UUID()
        var other = AudioLaneProgram()
        other.add(unrelated, boost: 1, stream: 1, into: join, outOf: nil)
        XCTAssertTrue(render(other, from: seconds(1.8), frames: 480).allSatisfy { $0 == 1 })
    }

    func testSplitAndTrimDoNotRestartAWordOrRevealTheOriginal() throws {
        var original = Project(name: "Interview")
        let mic = MediaItem(name: "Mic", kind: .audio, fileName: "mic.wav", duration: seconds(4), hasAudio: true)
        original.media = [mic]
        let id = try original.insert(media: mic.id, inTrack: original.audioTracks[0].id, at: .zero).id
        let spoken = TranscriptWord(text: "secret", start: seconds(1.5), duration: seconds(1))
        let files = [mic.id: Transcript(mediaID: mic.id, locale: "en", words: [spoken])]
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let word = try XCTUnwrap(original.censorHits(files, cleanup: cleanup).first)
        let line = TimedCaption(text: word.text, range: word.range, words: Project.captionWords([word]))
        let captions = try original.addCaptions(timed: [line])
        for sound in WordCensor.Sound.allCases {
            let pcm = WordCensor.encode([0.2, -0.5, 0.7, -0.2], reverse: sound == .reverse)
            var history = History(original)
            try history.perform("Censor") {
                try $0.autoCensor(files, choices: [word.id: sound], cleanup: cleanup, pitch: 877, level: 0.5,
                                  replacements: [word.id: [0: pcm]])
            }
            let censored = history.project
            XCTAssertEqual(censored.track(captions)?.clips.first?.title?.text, "s*****")
            for speed in [0.5, 1.0, 2.0] {
                for reversed in [false, true] {
                    try history.perform("Retime") {
                        _ = try $0.setSpeed(id, speed)
                        _ = try $0.setReversed(id, reversed)
                    }
                    let retimed = history.project
                    let cut = seconds(2 / speed), start = cut - seconds(0.005)
                    let before = render(retimed, from: start, frames: 480)
                    if sound == .mute { XCTAssertTrue(before.allSatisfy { $0 == 0 }) }
                    XCTAssertTrue(before.allSatisfy { abs($0) <= 0.5 })
                    try history.perform("Split") { _ = try $0.split(id, at: cut) }
                    let after = render(history.project, from: start, frames: 480)
                    XCTAssertTrue(zip(before, after).allSatisfy { abs($0 - $1) < 0.00001 }, "\(sound) at \(speed)×")
                    XCTAssertTrue(history.undo())
                    XCTAssertEqual(history.project, retimed)
                    try history.perform("Trim") { _ = try $0.trimStart(id, to: cut) }
                    let trimmed = render(history.project, from: cut, frames: 240)
                    XCTAssertEqual(trimmed, Array(after.suffix(240)))
                    XCTAssertEqual(history.project.track(captions)?.clips.first?.title?.text, "s*****")
                    XCTAssertTrue(history.undo())
                    if retimed != censored { XCTAssertTrue(history.undo()) }
                    XCTAssertEqual(history.project, censored)
                }
            }
            XCTAssertTrue(history.undo())
            XCTAssertEqual(history.project, original)
            XCTAssertTrue(history.redo())
            XCTAssertEqual(history.project, censored)
        }
    }

    func testCorrectedWordsKeepOriginalOutOfEveryJoinAndRespectFades() throws {
        var project = Project(name: "Correction")
        let mic = MediaItem(name: "Mic", kind: .audio, fileName: "mic.wav", duration: seconds(2), hasAudio: true)
        project.media = [mic]
        let id = try project.insert(media: mic.id, inTrack: project.audioTracks[0].id, at: .zero).id
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        func words(_ starts: [Double], duration: Double) -> [UUID: Transcript] {
            let spoken = starts.map { TranscriptWord(text: "secret", start: seconds($0), duration: seconds(duration)) }
            return [mic.id: Transcript(mediaID: mic.id, locale: "en", words: spoken)]
        }
        let original = words([0.75], duration: 0.5)
        let first = try XCTUnwrap(project.censorHits(original, cleanup: cleanup).first)
        try project.autoCensor(original, choices: [first.id: .mute], cleanup: cleanup, pitch: 880, level: 0.5)
        let corrected = words([0.75, 1], duration: 0.25)
        let prior = Set(project.previousCensors(corrected, cleanup: cleanup))
        let hits = project.censorHits(corrected, cleanup: cleanup)
        XCTAssertEqual(prior.count, 1)
        XCTAssertEqual(hits.count, 2)
        for sound in WordCensor.Sound.allCases {
            var history = History(project)
            let choices = Dictionary(uniqueKeysWithValues: hits.map { ($0.id, sound) })
            let pcm = WordCensor.encode([0.2, 0.8], reverse: sound == .reverse)
            let data = Dictionary(uniqueKeysWithValues: hits.map { ($0.id, [0: pcm]) })
            func apply(_ p: inout Project, removing: Set<PreviousCensor>) throws {
                try p.autoCensor(corrected, choices: choices, cleanup: cleanup, pitch: 877, level: 0.5,
                                 replacements: data, removing: removing)
            }
            XCTAssertThrowsError(try history.perform("Overlap") { try apply(&$0, removing: []) })
            XCTAssertEqual(history.project, project)
            try history.perform("Replace") { try apply(&$0, removing: prior) }
            XCTAssertTrue(history.undo())
            XCTAssertEqual(history.project, project)
            XCTAssertTrue(history.redo())
            for cut in [false, true] {
                if cut { try history.perform("Cut") { _ = try $0.split(id, at: seconds(1)) } }
                var lane = AudioLaneProgram()
                for var clip in history.project.audioTracks[0].clips {
                    clip.fadeIn = seconds(clip.duration.seconds / 2)
                    clip.fadeOut = clip.fadeIn
                    lane.add(clip)
                }
                for rate in [44_100, 48_000] {
                    let frames = rate / 50
                    let format = AudioFormat(sampleRate: Double(rate), channels: 2, maxFrames: frames)
                    let renderer = AudioLaneRenderer(lane, format: format)
                    // A voiced left channel, a silent right channel. Both must
                    // become the same mono treatment across the entire join.
                    var left = (0..<frames).map { Float(0.4 * cos(Double($0 - frames / 2) * 440 * .pi / Double(rate))) }
                    var right = [Float](repeating: 0, count: frames)
                    left.withUnsafeMutableBufferPointer { l in
                        right.withUnsafeMutableBufferPointer { r in
                            renderer.render([l.baseAddress!, r.baseAddress!], count: 2, frames: frames,
                                            start: seconds(0.99), flicksPerSample: Double(Time.perSecond) / Double(rate))
                        }
                    }
                    XCTAssertTrue(left == right, "Leaked original at \(rate) Hz, \(sound), cut \(cut)")
                    let peak = left.map { abs($0) }.max() ?? 0
                    if sound == .mute { XCTAssertEqual(peak, 0) } else { XCTAssertGreaterThan(peak, 0) }
                    if cut { XCTAssertLessThanOrEqual(peak, 0.011, "Replacement bypassed clip fades") }
                }
            }
        }
    }

    func testShortFragmentCannotPassOriginalSpeechAcrossACutOrIntoAnEcho() throws {
        for start in [1.999, 1.601] { // One millisecond of the word on the left or the right.
            var p = Project(name: "Short fragment")
            let mic = MediaItem(name: "Mic", kind: .audio, fileName: "mic.wav", duration: seconds(4), hasAudio: true)
            p.media = [mic]
            let clip = try p.insert(media: mic.id, inTrack: p.audioTracks[0].id, at: .zero)
            let word = TranscriptWord(text: "secret", start: seconds(start), duration: seconds(0.4))
            let files = [mic.id: Transcript(mediaID: mic.id, locale: "en", words: [word])]
            let rules = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
            let hits = p.censorHits(files, cleanup: rules)
            XCTAssertEqual(hits.count, 1)
            let choices = Dictionary(uniqueKeysWithValues: hits.map { ($0.id, WordCensor.Sound.mute) })
            try p.autoCensor(files, choices: choices, cleanup: rules, pitch: 880, level: 1)
            _ = try p.split(clip.id, at: seconds(2))
            var lane = AudioLaneProgram()
            for clip in p.audioTracks[0].clips { lane.add(clip) }
            var delay = AudioEffect(kind: .delay)
            delay.parameters["time"] = Animatable(value: 10)
            delay.parameters["feedback"] = Animatable(value: 0)
            delay.parameters["mix"] = Animatable(value: 1)
            for effects in [[], [delay]] {
                lane.stages = [.init(effects: effects, gain: 1, pan: 0)]
                for rate in [44_100, 48_000] {
                    let frames = rate / 20
                    let format = AudioFormat(sampleRate: Double(rate), channels: 1, maxFrames: frames)
                    let renderer = AudioLaneRenderer(lane, format: format)
                    var samples = [Float](repeating: 0, count: frames)
                    let cut = rate / 50
                    for i in (cut - 20)..<(cut + 20) { samples[i] = 1 }
                    // A separate click outside the word must still pass through the mixer.
                    samples[cut + (start < 1.9 ? 300 : -300)] = 0.5
                    samples.withUnsafeMutableBufferPointer {
                        renderer.render([$0.baseAddress!], count: 1, frames: frames, start: seconds(1.98),
                                        flicksPerSample: Double(Time.perSecond) / Double(rate))
                    }
                    XCTAssertEqual(samples.reduce(0) { $0 + abs($1) }, 0.5, accuracy: 0.001,
                                   "Cut at \(start), \(rate) Hz, delay \(effects.count)")
                }
            }
        }
    }

    func testSeekingAcrossManyWordsKeepsTheBleepOnItsVolumeRamp() throws {
        var project = Project(name: "Long interview")
        let mic = MediaItem(name: "Mic", kind: .audio, fileName: "mic.wav", duration: seconds(120), hasAudio: true)
        project.media = [mic]
        let id = try project.insert(media: mic.id, inTrack: project.audioTracks[0].id, at: .zero).id
        let words = (0..<120).map {
            TranscriptWord(text: "secret", start: seconds(Double($0) + 0.4), duration: seconds(0.2))
        }
        let files = [mic.id: Transcript(mediaID: mic.id, locale: "en", words: words)]
        let rules = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let hits = project.censorHits(files, cleanup: rules)
        let choices = Dictionary(uniqueKeysWithValues: hits.map { ($0.id, WordCensor.Sound.bleep) })
        try project.autoCensor(files, choices: choices, cleanup: rules, pitch: 877, level: 0.5)
        var clip = try XCTUnwrap(project.clip(id))
        clip.keyframes.volume = (0...240).map {
            Keyframe(time: seconds(Double($0) / 2), value: $0.isMultiple(of: 2) ? 0.8 : 0.4, easing: .easeInOut)
        }
        for reverse in [false, true] {
            clip.reversed = reverse
            var lane = AudioLaneProgram()
            lane.add(clip)
            let piece = try XCTUnwrap(lane.pieces.first)
            XCTAssertEqual(piece.censors.count, 120)
            for second in [119, 0, 57, 14] {
                let start = seconds(Double(second) + 0.49)
                let samples = render(lane, from: start, frames: 960)
                let word = try XCTUnwrap(piece.censors.first { $0.range.contains(start) })
                // Independent forward scan through the clip's volume ramps.
                var point = 0
                for i in samples.indices {
                    let t = start + seconds(Double(i) / 48_000)
                    while piece.envelope[point + 1].time <= t { point += 1 }
                    let a = piece.envelope[point], b = piece.envelope[point + 1]
                    let f = (t - a.time).seconds / (b.time - a.time).seconds
                    let gain = a.gain + (b.gain - a.gain) * f
                    let tone = 0.5 * sin(2 * Double.pi * 877 * (t - word.word.start).seconds)
                    XCTAssertEqual(samples[i], Float(tone * gain), accuracy: 1e-6)
                }
                let past = render(lane, from: word.range.end, frames: 32)
                XCTAssertTrue(past.allSatisfy { $0 == 1 })
            }
        }
    }

    func testOlderOverlappingEditsNeverSkipTheLongerMute() throws {
        var project = Project(name: "Overlapping words")
        let mic = MediaItem(name: "Mic", kind: .audio, fileName: "mic.wav", duration: seconds(3), hasAudio: true)
        project.media = [mic]
        var clip = try project.insert(media: mic.id, inTrack: project.audioTracks[0].id, at: .zero)
        let rules = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        func mute(_ start: Double, _ duration: Double) throws -> WordCensor {
            var edit = project
            let word = TranscriptWord(text: "secret", start: seconds(start), duration: seconds(duration))
            let files = [mic.id: Transcript(mediaID: mic.id, locale: "en", words: [word])]
            let hit = try XCTUnwrap(edit.censorHits(files, cleanup: rules).first)
            try edit.autoCensor(files, choices: [hit.id: .mute], cleanup: rules, pitch: 880, level: 1)
            return try XCTUnwrap(edit.clip(clip.id)?.censors?.first)
        }
        clip.censors = try [mute(0.5, 2), mute(1, 0.1)]
        var lane = AudioLaneProgram()
        lane.add(clip)
        XCTAssertTrue(render(lane, from: seconds(1.7), frames: 128).allSatisfy { $0 == 0 })
    }
}
