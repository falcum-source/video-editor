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
        for stream in [0, 1] {
            var left = AudioLaneProgram(), right = AudioLaneProgram()
            left.add(join.outgoing, boost: 1, stream: stream, into: nil, outOf: join)
            right.add(join.incoming, boost: 1, stream: stream, into: join, outOf: nil)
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
}
