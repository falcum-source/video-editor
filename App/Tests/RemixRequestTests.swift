import EditorCore
import XCTest
@testable import Editor

final class RemixRequestTests: XCTestCase {
    // 12 bars at 120 BPM, alternating chords and a louder kick on the downbeat.
    static func song() -> AnalysisSignal {
        let rate = AnalysisSignal.standardRate
        var samples = [Float](repeating: 0, count: Int(rate * 24))
        for i in samples.indices {
            let t = Double(i) / rate
            let phase = t.truncatingRemainder(dividingBy: 0.5)
            let chord = (Int(t) / 4).isMultiple(of: 2) ? 220.0 : 330.0
            let pulse = Int(2 * t).isMultiple(of: 4) ? 0.75 : 0.5
            let click = pulse * exp(-phase * 70) * sin(2 * .pi * phase * 985)
            samples[i] = Float(click + 0.1 * sin(2 * .pi * chord * t) + 0.07 * cos(3 * .pi * chord * t))
        }
        return AnalysisSignal(sampleRate: rate, samples: samples)
    }

    private func timeline(_ rate: FrameRate = .ntsc30) -> (Project, Clip) {
        var p = Project(name: "Game", settings: ProjectSettings(frameRate: rate))
        var media = MediaItem(name: "Recording", kind: .audio, fileName: "take.mov", duration: Time(seconds: 24), hasAudio: true)
        media.audioStreams = [MediaAudioStream(index: 0, trackID: 2, name: "Game"),
                              MediaAudioStream(index: 1, trackID: 3, name: "Music")]
        media.beats = BeatGrid(bpm: 80, beats: (0..<32).map { Time(seconds: Double($0) * 0.75) })
        p.media = [media]
        var clip = Clip(mediaID: media.id, start: rate.snap(Time(seconds: 2)), duration: rate.floor(media.duration))
        clip.audioStream = 1
        p.tracks[1].clips = [clip]
        let sibling = Clip(mediaID: media.id, start: clip.start, duration: clip.duration)
        p.tracks.append(Track(kind: .audio, name: "Game", clips: [sibling]))
        return (p, clip)
    }

    func testOppositeStereoPolarityKeepsTheIntroEndingAndRemixTiming() throws {
        let song = Self.song()
        let (p, clip) = timeline()
        for whole in [true, false] {
            var stereo: [Float] = []
            for (i, sample) in song.samples.enumerated() {
                let t = Double(i) / song.sampleRate
                stereo.append(sample)
                stereo.append(whole ? -sample : (t < 4 || t >= 20 ? -0.999 * sample : sample))
            }
            func read(_ size: Int) -> AnalysisSignal {
                var mix = MusicAnalysisMix(rate: song.sampleRate)
                var mono: [Float] = []
                for start in stride(from: 0, to: song.samples.count, by: size) {
                    let end = min(start + size, song.samples.count)
                    mix.append(stereo, frames: start..<end, to: &mono)
                }
                mix.finish(&mono)
                return AnalysisSignal(sampleRate: song.sampleRate, samples: mono)
            }
            let music = read(1024)
            XCTAssertEqual(music, read(311))
            if whole { XCTAssertEqual(music, song) }
            for length in [12.1, 36.1] {
                let request = try RemixRequest(p, clipID: clip.id, target: .duration(Time(seconds: length)))
                let (plan, grid) = try request.plan(music, settings: .init(), budget: 256e6,
                                                   progress: { _ in }, cancelled: { false })
                XCTAssertEqual(grid.bpm, 120, accuracy: 3)
                XCTAssertEqual(plan.songRange, TimeRange(start: .zero, duration: song.duration))
                XCTAssertEqual(plan.duration.seconds, length, accuracy: plan.beat.seconds)
                XCTAssertEqual(plan.extends, length > 24)
                XCTAssertTrue(plan.withinTolerance)
            }
        }
    }

    func testStereoAnalysisPreservesGapsAndTheUsableChannel() {
        var mix = MusicAnalysisMix(rate: AnalysisSignal.standardRate)
        var mono: [Float] = []
        mix.append([1, 1, 0.25, -0.25, 0.5, -0.5], frames: 1..<3, to: &mono)
        mono += [0, 0, 0] // late timestamp on the next buffer
        mix.append([0.75, -0.75], frames: 0..<1, to: &mono)
        mix.finish(&mono)
        XCTAssertEqual(mono, [0.25, 0.5, 0, 0, 0, 0.75])
        var ordinary: [Float] = []
        mix = MusicAnalysisMix(rate: AnalysisSignal.standardRate)
        mix.append([1, 0.5, -1, 0, 0.25, .nan, .infinity, -0.5, .nan, .nan], frames: 0..<5, to: &ordinary)
        mix.finish(&ordinary)
        XCTAssertEqual(ordinary, [0.75, -0.5, 0.25, -0.5, 0])
    }

    func testCutAndLoopUseMusicBeatsAndKeepOtherTracksIntact() throws {
        let signal = Self.song()
        for (rate, seconds, fade) in [(FrameRate.ntsc24, 12.1, MusicRemixCrossfade.short), (.ntsc30, 36.1, .beat)] {
            var (p, clip) = timeline(rate)
            let request = try RemixRequest(p, clipID: clip.id, target: .duration(Time(seconds: seconds)))
            let before = p
            XCTAssertEqual(request.stream, 1)
            XCTAssertNil(request.knownBeats)
            let (plan, grid) = try request.plan(signal, settings: MusicRemixSettings(crossfade: fade),
                                               budget: 256e6, progress: { _ in }, cancelled: { false })
            XCTAssertEqual(grid.bpm, 120, accuracy: 3)
            XCTAssertEqual(plan.extends, seconds > 24)
            XCTAssertEqual(plan.jumps.contains { $0.to < $0.from }, seconds > 24)
            let ids = try p.applyMusicRemix(plan, to: clip.id, at: request.range.start, crossfade: fade)
            XCTAssertGreaterThan(ids.count, 1)
            let pieces = p.tracks[1].clips
            XCTAssertEqual(ids, pieces.map(\.id))
            XCTAssertEqual(p.tracks[2], before.tracks[2])
            XCTAssertEqual(p.media, before.media)
            XCTAssertTrue(pieces.allSatisfy { $0.audioStreamIndex == 1 && rate.snap($0.start) == $0.start && rate.snap($0.end) == $0.end })
            XCTAssertTrue(zip(pieces, pieces.dropFirst()).allSatisfy { $0.end == $1.start })
            let joins = p.playedTransitions(trackIndex: 1)
            XCTAssertEqual(joins.count, pieces.count - 1)
            XCTAssertTrue(joins.allSatisfy { $0.window.duration >= rate.frame })
            let length = try XCTUnwrap(pieces.last).end - clip.start
            XCTAssertEqual(length.seconds, request.range.duration.seconds, accuracy: plan.beat.seconds + rate.frame.seconds)
            XCTAssertTrue(p.problems().isEmpty)
        }
    }

    func testRepeatedRemixPlansOnlyPlayableSamplesOnUnlinkedMovieTrack() throws {
        var (project, clip) = timeline()
        let song = Self.song()
        let duration = Time(seconds: 23.1)
        project.media[0].kind = .video
        project.media[0].duration = duration
        for index in [1, 2] {
            project.tracks[index].clips[0].duration = project.settings.frameRate.floor(duration)
        }
        let game = project.tracks[2]
        var samples: [Float] = []
        for start in stride(from: 0, to: song.samples.count, by: 1024) {
            let buffer = song.samples[start..<min(start + 1024, song.samples.count)]
            let alignment = try XCTUnwrap(AnalysisSampleAlignment(
                pts: Double(start) / song.sampleRate, rate: song.sampleRate, length: duration.seconds,
                written: samples.count, frames: buffer.count))
            XCTAssertEqual(alignment.gap, 0)
            let range = alignment.accepted
            samples.append(contentsOf: buffer[(start + range.lowerBound)..<(start + range.upperBound)])
        }
        let playable = AnalysisSignal(sampleRate: song.sampleRate, samples: samples)
        XCTAssertEqual(playable.duration.seconds, duration.seconds, accuracy: 1 / song.sampleRate)
        var id = clip.id
        for seconds in [12.1, 36.1] {
            let request = try RemixRequest(project, clipID: id, target: .duration(Time(seconds: seconds)))
            let (plan, _) = try request.plan(playable, settings: .init(), budget: 256e6,
                                             progress: { _ in }, cancelled: { false })
            let ids = try project.applyMusicRemix(plan, to: id)
            id = try XCTUnwrap(ids.last)
            let actual = try XCTUnwrap(project.clip(id)).end - clip.start
            XCTAssertEqual(actual.seconds, plan.duration.seconds, accuracy: 1.5 * project.settings.frameRate.frame.seconds)
            XCTAssertEqual(actual.seconds, seconds, accuracy: plan.beat.seconds)
            XCTAssertEqual(project.tracks[2], game)
            XCTAssertTrue(project.problems().isEmpty)
        }
    }

    func testPlacedPlanMatchesFrameRoundedClipsAndUndoIsAtomic() throws {
        let song = Self.song()
        let grid = try XCTUnwrap(BeatDetector.analyze(song))
        let features = MusicRemixer.features(song, grid: grid)
        for rate in [FrameRate.ntsc24, .ntsc30, .fps60] {
            let (before, clip) = timeline(rate)
            for target in [11.5, 12.1, 36.1] {
                let request = try RemixRequest(before, clipID: clip.id, target: .duration(Time(seconds: target)))
                let plan = try MusicRemixer.plan(features: features, target: request.range.duration)
                var history = History(before)
                let result = try history.perform("Remix music") { p in
                    let ids = try p.applyMusicRemix(plan, to: clip.id, at: request.range.start)
                    return try request.finishPlacement(plan, pieces: ids, in: &p, settings: .init()).plan
                }
                let after = history.project
                let pieces = after.audioTracks[0].clips
                let duration = try XCTUnwrap(pieces.last).end - request.range.start
                XCTAssertEqual(result.mediaID, clip.mediaID)
                XCTAssertEqual(result.target, request.range.duration)
                XCTAssertEqual(result.duration, duration)
                XCTAssertEqual(result.withinTolerance, abs((duration - result.target).seconds) <= plan.beat.seconds + 1e-6)
                XCTAssertEqual(result.segments.map(\.sourceStart), pieces.map(\.sourceStart))
                XCTAssertEqual(result.segments.map(\.sourceEnd), pieces.map(\.sourceRange.end))
                XCTAssertEqual(result.jumps.map(\.from), pieces.dropLast().map(\.sourceRange.end))
                XCTAssertEqual(result.jumps.map(\.to), pieces.dropFirst().map(\.sourceStart))
                XCTAssertEqual(result.jumps.map(\.similarity), plan.jumps.map(\.similarity))
                XCTAssertEqual(after.playedTransitions(trackIndex: 1).count, result.jumps.count)
                XCTAssertTrue(history.undo())
                XCTAssertEqual(history.project, before)
                XCTAssertFalse(history.canUndo)
                XCTAssertThrowsError(try history.perform("Incomplete remix") { p in
                    try p.setBeatGrid(grid, for: clip.mediaID)
                    let ids = try p.applyMusicRemix(plan, to: clip.id)
                    return try request.finishPlacement(plan, pieces: ids + [UUID()], in: &p, settings: .init())
                })
                XCTAssertEqual(history.project, before)
                XCTAssertTrue(history.redo())
                XCTAssertEqual(history.project, after)
            }
        }
    }

    func testLoopsUseLongestPlayableCrossfadeWithoutMovingEitherBeat() throws {
        let grid = BeatGrid(bpm: 120, beats: (0..<48).map { Time(seconds: Double($0) / 2) })
        let options = MusicRemixSettings(keepIntroBars: 0, keepOutroBars: 0, crossfade: .beat)
        let original = try MusicRemixer.plan(Self.song(), grid: grid, target: Time(seconds: 36), settings: options)
        let rates = [FrameRate.ntsc24, .ntsc30, .ntsc60, .fps24, .fps25, .fps30, .fps50, .fps60, FrameRate(120)]
        for rate in rates {
            let (before, clip) = timeline(rate)
            let end = rate.floor(original.songRange.end)
            // The outgoing half gets the extra frame on an odd length.
            for (head, tail) in [(0, 100), (1, 100), (100, 1), (100, 100), (0, 0)] {
                let from = end - rate.time(ofFrame: Int64(tail))
                let to = rate.time(ofFrame: Int64(head))
                var plan = original
                plan.segments = [.init(sourceStart: .zero, sourceEnd: from), .init(sourceStart: to, sourceEnd: end)]
                var jump = try XCTUnwrap(original.jumps.first)
                jump.from = from
                jump.to = to
                plan.jumps = [jump]
                plan.duration = from + (end - to)
                plan.target = plan.duration
                let request = try RemixRequest(before, clipID: clip.id, target: .duration(plan.target))
                var history = History(before)
                func apply(_ fade: MusicRemixCrossfade) throws -> (plan: MusicRemixPlan, shorterFade: Bool) {
                    try history.perform("Remix music") { p in
                        let ids = try p.applyMusicRemix(plan, to: clip.id, crossfade: fade)
                        return try request.finishPlacement(plan, pieces: ids, in: &p, settings: .init(crossfade: fade))
                    }
                }
                if tail == 0 {
                    XCTAssertThrowsError(try apply(.beat)) { XCTAssertEqual($0 as? RemixRequest.Failure, .handles) }
                    XCTAssertEqual(history.project, before)
                    XCTAssertFalse(history.canUndo)
                    XCTAssertFalse(try apply(.none).shorterFade)
                    XCTAssertTrue(history.project.playedTransitions(trackIndex: 1).isEmpty)
                } else {
                    let result = try apply(.beat)
                    XCTAssertEqual(result.plan.segments, plan.segments)
                    XCTAssertEqual(result.plan.jumps, plan.jumps)
                    XCTAssertEqual(result.plan.duration, plan.duration)
                    XCTAssertTrue(result.plan.withinTolerance)
                    let join = try XCTUnwrap(history.project.playedTransitions(trackIndex: 1).first)
                    let full = rate.floor(plan.beat)
                    let longest = min(full, rate.time(ofFrame: Int64(min(2 * head + 1, 2 * tail))))
                    XCTAssertEqual(join.window.duration, longest)
                    XCTAssertEqual(result.shorterFade, longest < full)
                    XCTAssertGreaterThanOrEqual(to, join.incoming.start - join.window.start)
                    XCTAssertGreaterThanOrEqual(end - from, join.window.end - join.outgoing.end)
                    XCTAssertEqual(join.incoming.loudness(rise: join.window).first?.gain, 0)
                    XCTAssertEqual(join.outgoing.loudness(fall: join.window).last?.gain, 0)
                }
                XCTAssertTrue(history.project.problems().isEmpty)
                XCTAssertTrue(history.undo())
                XCTAssertEqual(history.project, before)
                XCTAssertFalse(history.canUndo)
            }
        }
    }

    func testLongSongChecksSizeBeforeSpectraAndAllowsAlreadyFittingOrTrimmedMusic() throws {
        // A 30-minute grid with a low sample rate keeps this fixture small.
        var (p, _) = timeline(.fps30)
        p.media[0].duration = Time(seconds: 1800)
        p.media[0].beats = BeatGrid(bpm: 120, beats: (0..<3600).map { Time(seconds: Double($0) / 2) })
        let id = p.audioTracks[1].clips[0].id
        let song = AnalysisSignal(sampleRate: 100, samples: Array(repeating: 0.5, count: 180_000))
        var progress = 0.0
        func plan(_ length: Double, budget: Double, signal: AnalysisSignal) throws -> MusicRemixPlan {
            let request = try RemixRequest(p, clipID: id, target: .duration(Time(seconds: length)))
            return try request.plan(signal, settings: .init(), budget: budget, progress: { progress = $0 },
                                    cancelled: { false }).0
        }
        XCTAssertThrowsError(try plan(300, budget: 64e6, signal: song)) {
            XCTAssertEqual($0 as? RemixRequest.Failure, .memory)
        }
        XCTAssertEqual(progress, 0.5)
        XCTAssertThrowsError(try plan(1740, budget: 512e6, signal: song)) {
            XCTAssertEqual($0 as? MusicRemixError, .tooLong)
        }
        XCTAssertEqual(progress, 0.5)
        let unchanged = try plan(1800, budget: 64e6, signal: song)
        XCTAssertTrue(unchanged.jumps.isEmpty)
        XCTAssertEqual(unchanged.duration, song.duration)
        var trimmed = song
        for i in 2000..<trimmed.samples.count { trimmed.samples[i] = 0 }
        let short = try plan(12, budget: 64e6, signal: trimmed)
        XCTAssertLessThan(short.songRange.duration, Time(seconds: 21))
        XCTAssertTrue(short.withinTolerance)
    }

    func testRejectChangedTrackFileMarksAndLockButKeepUnrelatedEdits() throws {
        var (p, clip) = timeline()
        p.inPoint = Time(seconds: 1)
        p.outPoint = Time(seconds: 16)
        let request = try RemixRequest(p, clipID: clip.id, target: .marks)
        XCTAssertTrue(request.isCurrent(p))
        func changed(_ edit: (inout Project) -> Void) -> Bool {
            var copy = p
            edit(&copy)
            return !request.isCurrent(copy)
        }
        XCTAssertTrue(changed { $0.media[0].fileName = "replacement.mov" })
        XCTAssertTrue(changed { $0.tracks[1].clips[0].audioStream = 0 })
        XCTAssertTrue(changed { $0.tracks[1].clips[0].volume = 0.2 })
        XCTAssertTrue(changed { $0.outPoint = Time(seconds: 20) })
        XCTAssertTrue(changed { $0.tracks[1].locked = true })
        XCTAssertFalse(changed { $0.tracks[2].muted = true })
        XCTAssertThrowsError(try RemixRequest(p, clipID: clip.id, target: .marks, reference: 0))
        p.tracks[1].clips[0].audioStream = Clip.allAudioStreams
        let merged = try RemixRequest(p, clipID: clip.id, target: .marks, reference: 1)
        XCTAssertNil(merged.knownBeats)
        XCTAssertEqual(merged.stream, 1)
    }

    func testRemixCannotReplaceAnotherStreamOrRestoreProtectedWords() throws {
        var (p, clip) = timeline()
        let target = MusicRemixTarget.duration(Time(seconds: 12))
        var automated = p
        automated.tracks[1].clips[0].keyframes.volume = [Keyframe(time: .zero, value: 0)]
        XCTAssertThrowsError(try RemixRequest(automated, clipID: clip.id, target: target)) {
            XCTAssertEqual($0 as? RemixRequest.Failure, .animated)
        }
        let halves = try p.split(clip.id, at: Time(seconds: 6))
        _ = try p.group([halves.left, halves.right])
        try p.setAudioStream(halves.right, to: 0)
        XCTAssertThrowsError(try RemixRequest(p, clipID: halves.right, target: target)) {
            XCTAssertEqual($0 as? RemixRequest.Failure, .mixedEdits)
        }
        try p.ungroup([halves.left])
        try p.setAudioStream(halves.right, to: 1)
        let word = TranscriptWord(text: "secret", start: Time(seconds: 1), duration: Time(seconds: 0.5))
        let files = [clip.mediaID: Transcript(mediaID: clip.mediaID, locale: "en", words: [word])]
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let routes = [clip.mediaID: [1]]
        let hit = try XCTUnwrap(p.censorHits(files, cleanup: cleanup, sourceStreams: routes).first)
        try p.autoCensor(files, choices: [hit.id: .mute], cleanup: cleanup, pitch: 880, level: 0.2, sourceStreams: routes)
        let right = try RemixRequest(p, clipID: halves.right, target: target)
        XCTAssertFalse(right.protectsSpeech(in: p), "A full-song remix from the right piece could restore the word")
        let other = try RemixRequest(p, clipID: p.tracks[2].clips[0].id, target: target)
        XCTAssertTrue(other.protectsSpeech(in: p), "The game stream does not play the censored microphone")
    }

    func testLateStartGapPrerollAndResamplingJitterUseFileTime() throws {
        func align(_ pts: Double, _ written: Int) throws -> AnalysisSampleAlignment {
            try XCTUnwrap(AnalysisSampleAlignment(pts: pts, rate: 11_025, length: 24, written: written, frames: 1024))
        }
        XCTAssertEqual(try align(1, 0).gap, 11_025)
        XCTAssertEqual(try align(2, 21_050).gap, 1_000)
        XCTAssertEqual(try align(-0.01, 0).skip, 110)
        XCTAssertEqual(try align(1, 11_024).gap, 0)
        XCTAssertEqual(try align(1, 11_026).skip, 0)
        XCTAssertEqual(try align(24.2, 264_500).gap, 100)
        XCTAssertTrue(try align(24.2, 264_500).accepted.isEmpty)
        XCTAssertEqual(try align(24 - 0.02, 264_380).accepted, 0..<220)
        XCTAssertNil(AnalysisSampleAlignment(pts: .infinity, rate: 11_025, length: 24, written: 0, frames: 1024))
    }

    func testSavedBeatsCannotRemixSilenceAndRelinkUsesTheNewSong() throws {
        var (p, _) = timeline()
        let clip = p.audioTracks[1].clips[0]
        let target = MusicRemixTarget.duration(Time(seconds: 12))
        let old = try RemixRequest(p, clipID: clip.id, target: target)
        XCTAssertEqual(old.knownBeats?.bpm, 80)
        var silence = Self.song()
        silence.samples = Array(repeating: 0, count: silence.samples.count)
        XCTAssertThrowsError(try old.plan(silence, settings: .init(), budget: 256e6,
                                          progress: { _ in }, cancelled: { false })) {
            XCTAssertEqual($0 as? RemixRequest.Failure, .silent)
        }
        var replacement = p.media[0]
        replacement.fileName = "new.wav"
        replacement.beats = nil
        try p.relink(clip.mediaID, to: replacement)
        XCTAssertFalse(old.isCurrent(p))
        let updated = try RemixRequest(p, clipID: clip.id, target: target)
        XCTAssertNil(updated.knownBeats)
        let (_, grid) = try updated.plan(Self.song(), settings: .init(), budget: 256e6,
                                        progress: { _ in }, cancelled: { false })
        XCTAssertEqual(grid.bpm, 120, accuracy: 3)
    }

    func testPlanningMemoryIncludesQuadraticMatrixAndCancellationWins() throws {
        let count = 3 * 60 * 120
        let estimate = RemixRequest.planningBytes(beats: count, beatsPerBar: 4, samples: 0)
        XCTAssertGreaterThan(estimate, Double((count - 1) * (count - 1) * 4))
        let (p, clip) = timeline()
        let request = try RemixRequest(p, clipID: clip.id, target: .duration(Time(seconds: 12)))
        let signal = Self.song()
        XCTAssertThrowsError(try request.plan(signal, settings: .init(), budget: 1, progress: { _ in }, cancelled: { true })) {
            XCTAssertEqual($0 as? MusicRemixError, .cancelled)
        }
        XCTAssertThrowsError(try request.plan(signal, settings: .init(), budget: 1, progress: { _ in }, cancelled: { false })) {
            XCTAssertEqual($0 as? RemixRequest.Failure, .memory)
        }
    }
}
