import XCTest
@testable import EditorCore

/// Synthetic sounds for the analysis tests: click tracks, noise, silences.
enum TestSignals {
    /// A seeded generator so the tests are the same every run.
    struct Noise: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            var x = state
            x ^= x >> 33; x = x &* 0xff51afd7ed558ccd; x ^= x >> 33
            return x
        }
    }

    /// Clicks at `bpm` from `start` (a short decaying burst of noise and a 1 kHz tone); every `accentEvery`th one
    /// (from the first) louder and with a 60 Hz thump, like a kick on the bar's first beat. A little background
    /// noise throughout.
    static func clickTrack(bpm: Double, seconds: Double, start: Double = 0, accentEvery: Int = 4,
                           rate: Double = AnalysisSignal.standardRate, seed: UInt64 = 1) -> (AnalysisSignal, [Double]) {
        var noise = Noise(state: seed)
        let n = Int(seconds * rate)
        var x = (0..<n).map { _ in Float.random(in: -0.003...0.003, using: &noise) }
        var times: [Double] = []
        var t = start, k = 0
        while t < seconds - 0.1 {
            times.append(t)
            let accent = accentEvery > 0 && k % accentEvery == 0
            let at = Int(t * rate)
            let length = Int(0.08 * rate)
            for i in 0..<length where at + i < n {
                let s = Double(i) / rate
                let decay = exp(-s / 0.012)
                var v = 0.35 * decay * (Double(Float.random(in: -1...1, using: &noise)) + sin(2 * .pi * 1000 * s))
                if accent { v = 1.6 * v + 0.6 * exp(-s / 0.04) * sin(2 * .pi * 60 * s) }
                x[at + i] += Float(v)
            }
            t += 60 / bpm
            k += 1
        }
        return (AnalysisSignal(sampleRate: rate, samples: x), times)
    }

    /// Noise whose loudness swells and falls irregularly, like speech or a room.
    static func eventfulNoise(seconds: Double, rate: Double = AnalysisSignal.standardRate, seed: UInt64) -> [Float] {
        var noise = Noise(state: seed)
        let n = Int(seconds * rate)
        var out = [Float](repeating: 0, count: n)
        var level: Float = 0.2
        var i = 0
        while i < n {
            // Bursts of 30–300 ms at random levels, sometimes a pause.
            let length = Int(Double.random(in: 0.03...0.3, using: &noise) * rate)
            level = Bool.random(using: &noise) && Int.random(in: 0..<4, using: &noise) == 0 ? 0.01 : Float.random(in: 0.05...0.8, using: &noise)
            for j in i..<min(n, i + length) { out[j] = level * Float.random(in: -1...1, using: &noise) }
            i += length
        }
        return out
    }
}

final class BeatDetectionTests: XCTestCase {
    func testClickTrackGivesTempoBeatsAndDownbeats() throws {
        for (bpm, start) in [(120.0, 0.0), (95.0, 0.3), (140.0, 0.12)] {
            let (signal, clicks) = TestSignals.clickTrack(bpm: bpm, seconds: 16, start: start)
            let grid = try XCTUnwrap(BeatDetector.analyze(signal), "\(bpm)")
            XCTAssertEqual(grid.bpm, bpm, accuracy: 1.0, "\(bpm)")
            XCTAssertGreaterThan(grid.confidence, 0.3, "\(bpm)")
            // Every beat found is on a click (within 20 ms), and nearly every click is found.
            for beat in grid.beats {
                let nearest = clicks.min { abs($0 - beat.seconds) < abs($1 - beat.seconds) }!
                XCTAssertEqual(beat.seconds, nearest, accuracy: 0.02, "\(bpm): beat at \(beat.seconds)")
            }
            XCTAssertGreaterThanOrEqual(grid.beats.count, clicks.count - 2, "\(bpm)")
            // The accented clicks are the downbeats.
            for (i, beat) in grid.beats.enumerated() where grid.isDownbeat(i) {
                let k = clicks.firstIndex { abs($0 - beat.seconds) < 0.03 }!
                XCTAssertEqual(k % 4, 0, "\(bpm): downbeat on click \(k)")
            }
        }
    }

    func testTempoPrefersTheBeatNotItsHalfOrDouble() throws {
        let (signal, _) = TestSignals.clickTrack(bpm: 128, seconds: 12, accentEvery: 0)
        let grid = try XCTUnwrap(BeatDetector.analyze(signal, settings: BeatSettings(minBPM: 60, maxBPM: 200)))
        XCTAssertEqual(grid.bpm, 128, accuracy: 1)
        // A range that only allows the half tempo finds that.
        let slow = try XCTUnwrap(BeatDetector.analyze(signal, settings: BeatSettings(minBPM: 40, maxBPM: 80)))
        XCTAssertEqual(slow.bpm, 64, accuracy: 1)
    }

    func testSilenceAndTinySoundsGiveNoGrid() {
        XCTAssertNil(BeatDetector.analyze(AnalysisSignal(sampleRate: 11_025, samples: [Float](repeating: 0, count: 11_025 * 5))))
        XCTAssertNil(BeatDetector.analyze(AnalysisSignal(sampleRate: 11_025, samples: [0.1, -0.1, 0.2])))
        XCTAssertNil(BeatDetector.analyze(AnalysisSignal(sampleRate: 0, samples: [])))
    }

    func testSettingsAreClamped() {
        let s = BeatSettings(minBPM: .nan, maxBPM: 10, preferredBPM: 1000, beatsPerBar: 0, tightness: -5).clamped
        XCTAssertEqual(s.minBPM, 60)
        XCTAssertEqual(s.maxBPM, 120)
        XCTAssertEqual(s.preferredBPM, 120)
        XCTAssertEqual(s.beatsPerBar, 1)
        XCTAssertEqual(s.tightness, 1)
    }

    func testGridIsCleanedAndDownbeatsCount() {
        let grid = BeatGrid(bpm: .infinity, beats: [s(3), s(1), s(1), s(-1), s(2), s(50)], beatsPerBar: 2, firstDownbeat: 3,
                            confidence: 7).cleaned(length: s(10))
        XCTAssertEqual(grid.beats, [s(1), s(2), s(3)])
        XCTAssertEqual(grid.firstDownbeat, 1)
        XCTAssertEqual(grid.bpm, 120)
        XCTAssertEqual(grid.confidence, 1)
        XCTAssertEqual(grid.downbeats, [s(2)])
        XCTAssertFalse(grid.isDownbeat(0)); XCTAssertTrue(grid.isDownbeat(1)); XCTAssertTrue(grid.isDownbeat(-1))
    }

    func testDownmix() {
        let m = AnalysisSignal.downmix([1, 0, 0.5, 0.5, -1, 1], channels: 2, sampleRate: 100)
        XCTAssertEqual(m.samples, [0.5, 0.5, 0])
        XCTAssertEqual(m.duration, Time(seconds: 0.03))
    }

    func testOldMediaItemsDecodeWithoutBeats() throws {
        var item = MediaItem(name: "song", kind: .audio, fileName: "a.m4a", duration: s(10), hasAudio: true)
        let old = try JSONEncoder().encode(item)
        XCTAssertFalse(String(decoding: old, as: UTF8.self).contains("beats"))
        XCTAssertNil(try JSONDecoder().decode(MediaItem.self, from: old).beats)
        item.beats = BeatGrid(bpm: 120, beats: [s(0.5), s(1)])
        XCTAssertEqual(try JSONDecoder().decode(MediaItem.self, from: JSONEncoder().encode(item)), item)
    }
}

/// A song with a beat every half second from 0.5 s (downbeats every 4th from the first) on A2, and the video
/// cut into clips on V1.
func makeBeatProject(rate: FrameRate = .fps30) throws -> (Project, song: Clip, clips: [UUID]) {
    var (p, video, audio, _, v1, _) = makeProject()
    p.settings.frameRate = rate
    let a2 = p.addTrack(.audio)
    let song = try p.insert(media: audio, inTrack: a2, at: .zero, linkSound: false)
    try p.setBeatGrid(BeatGrid(bpm: 120, beats: (1..<120).map { Time(seconds: Double($0) * 0.5) }), for: audio)
    var ids: [UUID] = []
    var at = Time.zero
    for length in [1.3, 2.1, 0.7] {
        let c = try p.insert(media: video, inTrack: v1, at: at)
        try p.trimEnd(c.id, to: at + rate.snap(Time(seconds: length)))
        at = p.clip(c.id)!.end
        ids.append(c.id)
    }
    return (p, song, ids)
}

final class BeatEditTests: XCTestCase {
    func testTimelineBeatsFollowTheClip() throws {
        var (p, song, _) = try makeBeatProject()
        XCTAssertEqual(p.timelineBeats().prefix(3).map(\.time), [s(0.5), s(1), s(1.5)])
        XCTAssertTrue(p.timelineBeats()[0].isDownbeat)
        XCTAssertFalse(p.timelineBeats()[1].isDownbeat)
        // Moved by 2 s and starting 1 s into the song: beats at 2 + (0.5k − 1).
        let track = p.tracks.first { $0.clips.contains { $0.id == song.id } }!.id
        try p.trimStart(song.id, to: s(1))
        try p.move(song.id, toTrack: track, start: s(2))
        let beats = p.timelineBeats(clipIDs: [song.id])
        XCTAssertEqual(beats.first?.time, s(2))
        XCTAssertEqual(beats.first?.index, 1)
        // At double speed the beats come twice as often.
        try p.setSpeed(song.id, 2)
        let fast = p.timelineBeats(clipIDs: [song.id])
        XCTAssertEqual(fast[1].time - fast[0].time, s(0.25))
        // A freeze frame has none; clearing the grid removes them.
        try p.setBeatGrid(nil, for: song.mediaID)
        XCTAssertTrue(p.timelineBeats().isEmpty)
        XCTAssertThrowsError(try p.setBeatGrid(BeatGrid(bpm: 1, beats: []), for: UUID()))
    }

    func testSnapPointsWithBeats() throws {
        let (p, song, clips) = try makeBeatProject()
        let plain = p.snapPoints(ignoring: clips[0])
        let withBeats = p.snapPoints(ignoring: clips[0], beats: true)
        XCTAssertFalse(plain.contains(s(1.5)))
        XCTAssertTrue(withBeats.contains(s(1.5)))
        XCTAssertEqual(p.snapPoints(ignoring: clips[0], beats: false), plain)
        // Dragging the song itself: its own beats move with it.
        XCTAssertFalse(p.snapPoints(ignoring: song.id, beats: true).contains(s(1.5)))
        XCTAssertEqual(Project.snap(s(1.47), to: withBeats, tolerance: s(0.1)), s(1.5))
    }

    func testBeatMarkers() throws {
        var (p, song, _) = try makeBeatProject()
        XCTAssertEqual(try p.addBeatMarkers(clipID: song.id, every: 1, downbeatsOnly: true), 30)
        XCTAssertEqual(p.markers.first?.time, s(0.5))
        XCTAssertEqual(p.markers[1].time, s(2.5))
        XCTAssertEqual(p.markers.first?.name, "Bar 1")
        // Again: nothing new where markers are.
        XCTAssertEqual(try p.addBeatMarkers(clipID: song.id, every: 4), 0)
        XCTAssertEqual(try p.addBeatMarkers(clipID: song.id, every: 2), 30)
        XCTAssertEqual(p.problems(), [])
        let (_, video, _, _, _, _) = makeProject()
        _ = video
        XCTAssertThrowsError(try p.addBeatMarkers(clipID: UUID()))
    }

    func testCutToBeatsMakesEveryCutLandOnABeat() throws {
        for rate in [FrameRate.fps30, .ntsc30, .fps24] {
            var (p, _, clips) = try makeBeatProject(rate: rate)
            let trimmed = try p.cutToBeats(clips, every: 2)
            XCTAssertEqual(trimmed.count, 3)
            XCTAssertEqual(p.problems(), [])
            let beats = Set(p.timelineBeats().map { rate.snap($0.time) })
            // The first starts at 0 (no beat there): it ends 2 beats after the first beat at or after its start.
            XCTAssertEqual(p.clip(clips[0])?.end, rate.snap(s(1.5)))
            for id in clips {
                let c = p.clip(id)!
                XCTAssertTrue(beats.contains(c.end), "\(rate): cut at \(c.end.seconds)")
            }
            XCTAssertEqual(p.clip(clips[1])?.start, p.clip(clips[0])?.end)
            XCTAssertEqual(p.clip(clips[1])?.end, rate.snap(s(2.5)))
            XCTAssertEqual(p.clip(clips[2])?.end, rate.snap(s(3.5)))
            // Linked sound went along.
            for id in clips { for l in p.linkedClips(of: id) { XCTAssertEqual(l.range, p.clip(id)!.range) } }
        }
    }

    func testCutToBeatsStopsAtTheMediaAndNeedsBeats() throws {
        var (p, song, clips) = try makeBeatProject()
        // Every 40 beats (20 s): the 10 s video can't, so each ends on the last beat it reaches.
        try p.cutToBeats([clips[0]], every: 40)
        let c = p.clip(clips[0])!
        XCTAssertLessThanOrEqual(c.duration, s(10))
        XCTAssertEqual(c.end, s(10))
        XCTAssertEqual(p.problems(), [])
        // With the beat source named, the same.
        var q = p
        XCTAssertNoThrow(try q.cutToBeats([clips[1]], every: 1, beatSource: song.id))
        // Without beats: outOfRange, and nothing changes.
        try p.setBeatGrid(nil, for: song.mediaID)
        let before = p
        XCTAssertThrowsError(try p.cutToBeats(clips)) { XCTAssertEqual($0 as? EditError, .outOfRange) }
        XCTAssertEqual(p, before)
        XCTAssertThrowsError(try p.cutToBeats([UUID()])) { XCTAssertEqual($0 as? EditError, .noSuchClip) }
    }

    func testSplitAtBeats() throws {
        var (p, _, clips) = try makeBeatProject()
        let second = p.clip(clips[1])!   // 1.3 … 3.4
        let pieces = try p.splitAtBeats([clips[1]], every: 2)
        // Beats at 1.5, 2, 2.5, 3 inside: every 2nd from 1.5 → cuts at 1.5 and 2.5.
        XCTAssertEqual(pieces.count, 2)
        XCTAssertEqual(p.clip(clips[1])?.end, s(1.5))
        XCTAssertEqual(Set(pieces.compactMap { p.clip($0)?.start }), [s(1.5), s(2.5)])
        XCTAssertEqual(pieces.compactMap { p.clip($0) }.map(\.end).max(), second.end)
        XCTAssertEqual(p.problems(), [])
        // A clip with no beat inside: outOfRange.
        var q = p
        try q.setBeatGrid(BeatGrid(bpm: 1, beats: [s(59)]), for: q.clip(clips[0])!.mediaID)   // the video's own grid
        XCTAssertThrowsError(try q.splitAtBeats([pieces[0]], beatSource: clips[0]))
    }
}

final class SilenceTests: XCTestCase {
    /// A waveform with sound (0.5 peak) except in the given silent stretches (seconds).
    func waveform(seconds: Double, silent: [ClosedRange<Double>], rate: Double = 8_000, floor: Float = 0) -> Waveform {
        var b = WaveformBuilder(sampleRate: rate, channels: 1, samplesPerPeak: 40)
        var noise = TestSignals.Noise(state: 3)
        let samples = (0..<Int(seconds * rate)).map { i -> Float in
            let t = Double(i) / rate
            return silent.contains { $0.contains(t) } ? floor * Float.random(in: -1...1, using: &noise)
                : (Bool.random(using: &noise) ? 0.5 : -0.5)
        }
        b.append(samples)
        return b.finish()
    }

    func testDetectorOnALevelCurve() {
        let step = Time(seconds: 0.01)
        // 1 s loud, 1 s silent (with a 20 ms click in it), 0.3 s silent after 0.5 s loud, 0.5 s loud, 1 s silent.
        var levels: [Double] = Array(repeating: -6, count: 100) + Array(repeating: -.infinity, count: 100)
        levels[150] = -6; levels[151] = -6
        levels += Array(repeating: -6, count: 50) + Array(repeating: -60, count: 30) + Array(repeating: -6, count: 50)
        levels += Array(repeating: -.infinity, count: 100)
        let found = SilenceDetector.silences(levels: levels, start: .zero, step: step, settings: SilenceSettings(),
                                             frameRate: .fps30)
        let r = FrameRate.fps30
        XCTAssertEqual(found, [TimeRange(start: r.ceil(s(1.1)), end: r.floor(s(1.9))),
                               // At the very end, no padding after. (The 0.3 s at −60 dB is too short.)
                               TimeRange(start: r.ceil(s(3.4)), end: r.floor(s(4.3)))])
        // A click longer than the ignore time breaks the silence in two halves, each too short.
        var strict = SilenceSettings(); strict.ignoreSoundsShorterThan = .zero; strict.minLength = s(0.6)
        XCTAssertEqual(SilenceDetector.silences(levels: levels, start: .zero, step: step, settings: strict, frameRate: .fps30).count, 1)
        // A lower threshold: −60 counts as sound... and it's short anyway.
        XCTAssertTrue(SilenceDetector.silences(levels: [], start: .zero, step: step, settings: SilenceSettings(), frameRate: .fps30).isEmpty)
        // Silence at the very start is cut from 0.
        let lead = SilenceDetector.silences(levels: Array(repeating: -.infinity, count: 100) + Array(repeating: 0, count: 50),
                                            start: .zero, step: step, settings: SilenceSettings(), frameRate: .fps30)
        XCTAssertEqual(lead, [TimeRange(start: .zero, end: r.floor(s(0.9)))])
    }

    func testFindAndRemoveSilencesAcrossLinkedPictureAndSound() throws {
        for rate in [FrameRate.fps30, .ntsc30] {
            var (p, video, _, _, v1, _) = makeProject()
            p.settings.frameRate = rate
            let clip = try p.insert(media: video, inTrack: v1, at: .zero)   // 10 s, its sound linked on A1
            let wave = waveform(seconds: 10, silent: [2...4, 6.2...6.5, 8...10])
            let found = p.findSilences(waveforms: [video: wave])
            XCTAssertEqual(found.count, 2, "\(rate)")
            XCTAssertEqual(found[0].start.seconds, 2.1, accuracy: 0.05)
            XCTAssertEqual(found[0].end.seconds, 3.9, accuracy: 0.05)
            XCTAssertEqual(found[1].end, p.duration)
            for r in found { XCTAssertEqual(rate.snap(r.start), r.start); XCTAssertEqual(rate.snap(r.end), r.end) }
            let before = p.duration
            let cut = try p.removeSilences(found)
            XCTAssertEqual(p.problems(), [])
            XCTAssertEqual(p.duration, before - cut.reduce(.zero) { $0 + $1.duration })
            // Picture and sound were cut together and are still linked pairs.
            XCTAssertEqual(p.tracks[0].clips.count, 2)
            XCTAssertEqual(p.tracks[0].clips.map(\.range), p.tracks[1].clips.map(\.range))
            XCTAssertEqual(p.linkProblems(), [])
            _ = clip
        }
    }

    func testMutedTracksAndThresholdAndWithin() throws {
        var (p, video, audio, _, v1, a1) = makeProject()
        let picture = try p.insert(media: video, inTrack: v1, at: .zero)
        _ = picture
        let a2 = p.addTrack(.audio)
        _ = try p.insert(media: audio, inTrack: a2, at: .zero)
        let quietVideo = waveform(seconds: 10, silent: [3...6])
        let music = waveform(seconds: 60, silent: [])
        // The music plays through the video's silence: nothing to cut.
        XCTAssertTrue(p.findSilences(waveforms: [video: quietVideo, audio: music], within: TimeRange(start: .zero, end: s(10))).isEmpty)
        // Only the dialogue track counted: found (and after the video, to the music's end, nothing plays on it).
        let dialogue = p.findSilences(waveforms: [video: quietVideo, audio: music], tracks: [a1])
        XCTAssertEqual(dialogue.count, 2)
        XCTAssertEqual(dialogue.first?.start.seconds ?? 0, 3.1, accuracy: 0.05)
        XCTAssertEqual(dialogue.last?.end, p.duration)
        // Music track muted: found as well.
        try p.setTrackMuted(a2, true)
        let found = p.findSilences(waveforms: [video: quietVideo, audio: music], within: TimeRange(start: s(4), end: s(10)))
        XCTAssertEqual(found.first?.start, s(4))
        // A threshold above the sound's level: everything is silent.
        var loudOnly = SilenceSettings(); loudOnly.threshold = -1
        XCTAssertEqual(p.findSilences(waveforms: [video: quietVideo], settings: loudOnly, tracks: [a1]).first?.start, .zero)
        XCTAssertThrowsError(try p.removeSilences([]))
    }

    func testSettingsClamp() {
        var s = SilenceSettings(threshold: .nan, minLength: Time(seconds: -1), padding: Time(seconds: -1))
        s.step = .zero
        let c = s.clamped
        XCTAssertEqual(c.threshold, -40)
        XCTAssertEqual(c.minLength, .zero)
        XCTAssertEqual(c.padding, .zero)
        XCTAssertEqual(c.step, Time(seconds: 0.005))
    }
}

final class AudioSyncTests: XCTestCase {
    func testFindsTheOffsetOfTwoRecordingsOfTheSameSound() throws {
        let rate = 8_000.0
        let source = TestSignals.eventfulNoise(seconds: 40, rate: rate, seed: 7)
        // The camera recorded 5…35 s of it, the microphone 12.3456…40 s, quieter, with its own hiss, inverted.
        let camera = AnalysisSignal(sampleRate: rate, samples: Array(source[Int(5 * rate)..<Int(35 * rate)]))
        var hiss = TestSignals.Noise(state: 99)
        let micStart = Int(12.3456 * rate)
        let mic = AnalysisSignal(sampleRate: rate, samples: source[micStart...].map { -0.3 * $0 + Float.random(in: -0.01...0.01, using: &hiss) })
        let result = try XCTUnwrap(AudioSync.offset(of: mic, against: camera))
        // The mic starts 7.3456 s into the camera's recording.
        XCTAssertEqual(result.offset.seconds, 7.3456, accuracy: 0.0005)
        XCTAssertGreaterThan(result.confidence, 0.6)
        // The other way round: negative.
        let back = try XCTUnwrap(AudioSync.offset(of: camera, against: mic))
        XCTAssertEqual(back.offset.seconds, -7.3456, accuracy: 0.0005)
        // A limit on how far apart they may be that excludes it: something else, found with little confidence.
        if let limited = AudioSync.offset(of: mic, against: camera, maxLag: s(2)) {
            XCTAssertLessThan(limited.confidence, AudioSyncResult.trustworthy)
        }
    }

    func testUnrelatedSoundsHaveLowConfidence() throws {
        let a = AnalysisSignal(sampleRate: 8_000, samples: TestSignals.eventfulNoise(seconds: 20, rate: 8_000, seed: 1))
        let b = AnalysisSignal(sampleRate: 8_000, samples: TestSignals.eventfulNoise(seconds: 20, rate: 8_000, seed: 2))
        let r = try XCTUnwrap(AudioSync.offset(of: b, against: a))
        XCTAssertLessThan(r.confidence, AudioSyncResult.trustworthy)
        XCTAssertNil(AudioSync.offset(of: AnalysisSignal(sampleRate: 8_000, samples: []), against: a))
        let silent = AnalysisSignal(sampleRate: 8_000, samples: [Float](repeating: 0, count: 80_000))
        XCTAssertNil(AudioSync.offset(of: silent, against: a))
    }

    func testOffsetsAgainstTheFirst() {
        let source = TestSignals.eventfulNoise(seconds: 30, rate: 8_000, seed: 11)
        let a = AnalysisSignal(sampleRate: 8_000, samples: Array(source[0..<160_000]))
        let b = AnalysisSignal(sampleRate: 8_000, samples: Array(source[40_000...]))
        let r = AudioSync.offsets([a, b])
        XCTAssertEqual(r[0]?.offset, .zero)
        XCTAssertEqual(r[1]?.offset.seconds ?? 0, 5, accuracy: 0.001)
    }

    func testSyncClipsMovesTheClipAndItsLinkedSound() throws {
        var (p, video, audio, _, v1, _) = makeProject()
        let camera = try p.insert(media: video, inTrack: v1, at: s(1))
        let a2 = p.addTrack(.audio)
        let mic = try p.insert(media: audio, inTrack: a2, at: s(20))
        // The mic's file starts 2.5 s into the camera's file: the camera clip shows its file from 0 at 1 s.
        XCTAssertEqual(try p.syncedStart(of: mic.id, to: camera.id, offset: s(2.5)), s(3.5))
        try p.syncClips(to: camera.id, offsets: [mic.id: s(2.5)])
        XCTAssertEqual(p.clip(mic.id)?.start, s(3.5))
        XCTAssertEqual(p.problems(), [])
        // Started recording 3 s before the camera clip's start: its head is trimmed off at 0.
        try p.syncClips(to: camera.id, offsets: [mic.id: s(-3)])
        XCTAssertEqual(p.clip(mic.id)?.start, .zero)
        XCTAssertEqual(p.clip(mic.id)?.sourceStart, s(2))
        // The camera's own linked sound named too: left alone.
        let cameraSound = p.linkedClips(of: camera.id).first { $0.id != camera.id }!
        try p.syncClips(to: camera.id, offsets: [cameraSound.id: s(5)])
        XCTAssertEqual(p.clip(camera.id)?.start, s(1))
        // Different speeds can't be synced.
        try p.setSpeed(mic.id, 2)
        XCTAssertThrowsError(try p.syncClips(to: camera.id, offsets: [mic.id: s(1)])) { XCTAssertEqual($0 as? EditError, .outOfRange) }
    }

    func testSyncRefusesWhenSomethingIsInTheWay() throws {
        var (p, video, audio, _, v1, a1) = makeProject()
        let camera = try p.insert(media: video, inTrack: v1, at: .zero)
        let mic = try p.insert(media: audio, inTrack: a1, at: s(30))
        let before = p
        // A1 holds the camera's own sound from 0 to 10: the mic can't go to 2 s there.
        XCTAssertThrowsError(try p.syncClips(to: camera.id, offsets: [mic.id: s(2)])) { XCTAssertEqual($0 as? EditError, .noRoom) }
        XCTAssertEqual(p, before)
    }

    func testMulticamFromOffsets() throws {
        var (p, video, audio, _, _, _) = makeProject()
        let id = try p.createMulticam(media: [video, audio], sync: .offsets([.zero, s(-2)]))
        let tracks = p.nestedSequence(id)!.tracks
        let videoStart = tracks.first { $0.kind == .video }!.clips[0].start
        let audioStarts = tracks.filter { $0.kind == .audio }.map { $0.clips[0] }
        XCTAssertEqual(videoStart, s(2))
        XCTAssertTrue(audioStarts.contains { $0.mediaID == audio && $0.start == .zero })
        XCTAssertEqual(p.problems(), [])
    }
}

/// Random beat, silence and sync edits for the random-edit test (EditTests.swift, cases 56–59).
enum AudioAnalysisEdits {
    static func random<R: RandomNumberGenerator>(_ p: inout Project, kind: Int, clip: Clip?, time: Time, dice: inout R) throws {
        let clips = p.tracks.flatMap(\.clips)
        switch kind {
        case 56:
            // A beat grid on a file (sometimes odd values), then cut to the beat; both or neither.
            var q = p
            if let item = p.media.filter({ $0.kind == .video || $0.kind == .audio }).randomElement(using: &dice) {
                let gap = Double.random(in: 0.2...1.5, using: &dice)
                let first = Double.random(in: -1...2, using: &dice)
                let beats = (0..<200).map { Time(seconds: first + Double($0) * gap) }
                try q.setBeatGrid(BeatGrid(bpm: 60 / gap, beats: beats, beatsPerBar: Int.random(in: 0...5, using: &dice),
                                           firstDownbeat: Int.random(in: -3...7, using: &dice)), for: item.id)
            }
            let some = Array(clips.shuffled(using: &dice).prefix(Int.random(in: 1...4, using: &dice))).map(\.id)
            if !some.isEmpty, Int.random(in: 0..<4, using: &dice) > 0 { try q.cutToBeats(some, every: Int.random(in: 0...4, using: &dice)) }
            p = q
        case 57:
            let some = Array(clips.shuffled(using: &dice).prefix(Int.random(in: 1...3, using: &dice))).map(\.id)
            if Bool.random(using: &dice) {
                if !some.isEmpty { try p.splitAtBeats(some, every: Int.random(in: 1...3, using: &dice)) }
            } else if let clip {
                try p.addBeatMarkers(clipID: clip.id, every: Int.random(in: 0...3, using: &dice),
                                     downbeatsOnly: Bool.random(using: &dice))
            }
        case 58:
            // Silence removal with made-up waveforms (some media without one).
            var waves: [UUID: Waveform] = [:]
            for item in p.media where item.kind == .video || item.kind == .audio {
                guard Int.random(in: 0..<4, using: &dice) > 0 else { continue }
                var b = WaveformBuilder(sampleRate: 1_000, channels: 1, samplesPerPeak: 10)
                let n = Int(item.duration.seconds * 1_000)
                var level: Float = 0
                b.append((0..<n).map { i in
                    if i % 200 == 0 { level = Bool.random(using: &dice) ? 0 : Float.random(in: 0...1, using: &dice) }
                    return i % 2 == 0 ? level : -level
                })
                waves[item.id] = b.finish()
            }
            var settings = SilenceSettings(threshold: Double.random(in: -80...0, using: &dice),
                                           minLength: Time(seconds: Double.random(in: 0...2, using: &dice)),
                                           padding: Time(seconds: Double.random(in: -0.1...0.5, using: &dice)))
            settings.ignoreSoundsShorterThan = Time(seconds: Double.random(in: 0...0.3, using: &dice))
            let found = p.findSilences(waveforms: waves, settings: settings)
            for r in found { XCTAssertEqual(p.settings.frameRate.snap(r.start), r.start) }
            try p.removeSilences(Array(found.shuffled(using: &dice).prefix(Int.random(in: 0...5, using: &dice))))
        default:
            // Syncing a clip to another by a random offset.
            guard let clip, let reference = clips.randomElement(using: &dice) else { return }
            try p.syncClips(to: reference.id, offsets: [clip.id: time])
        }
    }
}
