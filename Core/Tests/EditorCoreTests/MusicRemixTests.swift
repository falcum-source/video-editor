import XCTest
@testable import EditorCore

/// Synthetic songs for the remix: sections of sustained chords (each its own notes and loudness) over a click
/// track at 120 BPM, 4/4, a kick on every bar's first beat.
enum RemixSongs {
    struct Section { var notes: [Double]; var level: Double; var bars: Int }

    static let intro = Section(notes: [220, 261.63, 329.63], level: 0.08, bars: 4)      // A minor, soft
    static let verse = Section(notes: [174.61, 220, 261.63], level: 0.12, bars: 4)      // F
    static let chorus = Section(notes: [261.63, 329.63, 392], level: 0.2, bars: 4)      // C, loud
    static let bridge = Section(notes: [293.66, 369.99, 440], level: 0.15, bars: 4)     // D
    static let outro = Section(notes: [196, 246.94, 293.66], level: 0.07, bars: 4)      // G, soft

    /// Intro, verse, chorus, verse, chorus, bridge, chorus, outro: 32 bars, 64 s, then half a second of silence.
    static func song(_ sections: [Section] = [intro, verse, chorus, verse, chorus, bridge, chorus, outro],
                     rate: Double = AnalysisSignal.standardRate) -> (AnalysisSignal, BeatGrid) {
        let bars = sections.reduce(0) { $0 + $1.bars }
        let seconds = Double(bars) * 2
        let (clicks, times) = TestSignals.clickTrack(bpm: 120, seconds: seconds + 0.5, rate: rate)
        var x = clicks.samples
        // No clicks in the half second after the song.
        for i in Int(seconds * rate)..<x.count { x[i] = 0 }
        var at = 0.0
        for section in sections {
            let a = Int(at * rate), b = Int((at + Double(section.bars) * 2) * rate)
            for i in a..<min(b, x.count) {
                let t = Double(i) / rate
                var v = 0.0
                for f in section.notes { v += sin(2 * .pi * f * t) }
                x[i] += Float(section.level * v)
            }
            at += Double(section.bars) * 2
        }
        let beats = times.filter { $0 < seconds - 0.01 }.map { Time(seconds: $0) }
        return (AnalysisSignal(sampleRate: rate, samples: x), BeatGrid(bpm: 120, beats: beats, beatsPerBar: 4))
    }
}

final class MusicRemixTests: XCTestCase {
    static let shared = RemixSongs.song()
    var signal: AnalysisSignal { Self.shared.0 }
    var grid: BeatGrid { Self.shared.1 }

    func check(_ plan: MusicRemixPlan, target: Double, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(plan.duration.seconds, target, accuracy: 0.5 + 1e-3, "length", file: file, line: line)
        XCTAssertTrue(plan.withinTolerance, file: file, line: line)
        XCTAssertEqual(plan.segments.reduce(Time.zero) { $0 + $1.duration }, plan.duration, file: file, line: line)
        XCTAssertEqual(plan.segments.count, plan.jumps.count + 1, file: file, line: line)
        // Intro and outro kept: from the song's start, to its end, at least two bars each.
        XCTAssertEqual(plan.segments.first?.sourceStart, plan.songRange.start, file: file, line: line)
        XCTAssertEqual(plan.segments.last?.sourceEnd, plan.songRange.end, file: file, line: line)
        XCTAssertGreaterThanOrEqual(plan.segments.first!.duration.seconds, 4 - 1e-6, file: file, line: line)
        XCTAssertGreaterThanOrEqual(plan.segments.last!.duration.seconds, 4 - 1e-6, file: file, line: line)
        for (jump, (a, b)) in zip(plan.jumps, zip(plan.segments, plan.segments.dropFirst())) {
            XCTAssertEqual(jump.from, a.sourceEnd, file: file, line: line)
            XCTAssertEqual(jump.to, b.sourceStart, file: file, line: line)
        }
    }

    func testTheSongIsFound() {
        let range = MusicRemixer.songRange(signal)
        XCTAssertEqual(range.start.seconds, 0, accuracy: 0.06)
        XCTAssertEqual(range.end.seconds, 64.25, accuracy: 0.1)
        let f = MusicRemixer.features(signal, grid: grid)
        XCTAssertEqual(f.beats.count, 128)
        XCTAssertEqual(f.units, 127)
        XCTAssertEqual(Array(f.phase.prefix(5)), [0, 1, 2, 3, 0])
        // The choruses sound alike, the chorus and the verse don't.
        let chorus1 = 4 * 8 + 2, chorus2 = 4 * 16 + 2, verse = 4 * 4 + 2
        XCTAssertGreaterThan(MusicRemixer.similarity(f, chorus1, chorus2), 0.95)
        XCTAssertLessThan(MusicRemixer.similarity(f, chorus1, verse), MusicRemixer.similarity(f, chorus1, chorus2) - 0.1)
    }

    func testShortenedOnDownbeatsBetweenPlacesThatSoundAlike() throws {
        let plan = try MusicRemixer.plan(signal, grid: grid, target: s(30))
        check(plan, target: 30)
        XCTAssertFalse(plan.extends)
        XCTAssertFalse(plan.jumps.isEmpty)
        XCTAssertLessThanOrEqual(plan.jumps.count, 2)
        for jump in plan.jumps {
            XCTAssertTrue(jump.onDownbeat)
            XCTAssertTrue(jump.keepsBar)
            XCTAssertGreaterThan(jump.similarity, 0.9)
            // A whole number of bars from each other.
            XCTAssertEqual((jump.from - jump.to).seconds.truncatingRemainder(dividingBy: 2), 0, accuracy: 1e-6)
        }
    }

    func testEveryTargetLandsWithinABeat() throws {
        for target in [20.0, 31.0, 37.5, 45.25, 55.0, 63.0] {
            let plan = try MusicRemixer.plan(signal, grid: grid, target: Time(seconds: target))
            check(plan, target: target)
        }
    }

    func testOddLengthsBreakTheBarOnlyWhenTheyMust() throws {
        // 31.25 s: whole bars plus the 0.25 s tail make 30.25 or 32.25 s; within a beat both are fine.
        let even = try MusicRemixer.plan(signal, grid: grid, target: s(32.25))
        XCTAssertTrue(even.jumps.allSatisfy(\.keepsBar))
        // A beat and a half off any bar: a jump that breaks the bar is needed to get within a beat.
        let odd = try MusicRemixer.plan(signal, grid: grid, target: s(33.25), settings: MusicRemixSettings(toleranceBeats: 0.5))
        XCTAssertEqual(odd.duration.seconds, 33.25, accuracy: 0.25 + 1e-3)
        XCTAssertTrue(odd.jumps.contains { !$0.keepsBar })
    }

    func testExtendedByPlayingSectionsAgain() throws {
        let plan = try MusicRemixer.plan(signal, grid: grid, target: s(100))
        check(plan, target: 100)
        XCTAssertTrue(plan.extends)
        XCTAssertTrue(plan.jumps.contains { $0.to < $0.from })
        for jump in plan.jumps { XCTAssertGreaterThan(jump.similarity, 0.9) }
        // Twice the song and more.
        check(try MusicRemixer.plan(signal, grid: grid, target: s(150)), target: 150)
    }

    func testTheSongAsItIsWhenItFits() throws {
        let plan = try MusicRemixer.plan(signal, grid: grid, target: plan0Length)
        XCTAssertEqual(plan.segments.count, 1)
        XCTAssertTrue(plan.jumps.isEmpty)
    }
    var plan0Length: Time { MusicRemixer.songRange(signal).duration }

    func testSameInputSameRemix() throws {
        let a = try MusicRemixer.plan(signal, grid: grid, target: s(41))
        let b = try MusicRemixer.plan(signal, grid: grid, target: s(41))
        XCTAssertEqual(a, b)
    }

    func testBeatsFoundWhenNoneAreGiven() throws {
        let plan = try MusicRemixer.plan(signal, grid: nil, target: s(30))
        XCTAssertEqual(plan.duration.seconds, 30, accuracy: 0.55)
        XCTAssertEqual(plan.segments.first?.sourceStart, plan.songRange.start)
        XCTAssertEqual(plan.segments.last?.sourceEnd, plan.songRange.end)
    }

    func testRefusalsAndCancel() {
        XCTAssertThrowsError(try MusicRemixer.plan(AnalysisSignal(sampleRate: 11_025, samples: [Float](repeating: 0, count: 50_000)),
                                                   grid: nil, target: s(5))) { XCTAssertEqual($0 as? MusicRemixError, .noBeat) }
        XCTAssertThrowsError(try MusicRemixer.plan(signal, grid: grid, target: s(30), isCancelled: { true })) {
            XCTAssertEqual($0 as? MusicRemixError, .cancelled)
        }
        // A song of two bars can't be cut.
        let (short, shortGrid) = RemixSongs.song([RemixSongs.Section(notes: [220], level: 0.1, bars: 2)])
        XCTAssertThrowsError(try MusicRemixer.plan(short, grid: shortGrid, target: s(2))) {
            XCTAssertEqual($0 as? MusicRemixError, .tooShort)
        }
        var progress: [Double] = []
        _ = try? MusicRemixer.plan(signal, grid: grid, target: s(30), progress: { progress.append($0) })
        XCTAssertEqual(progress.last, 1)
        XCTAssertEqual(progress, progress.sorted())
    }

    // MARK: On the timeline

    /// The 64.5 s song on A1 from 2 s, and a video on V1 ending at 32 s.
    func makeRemixProject() throws -> (Project, song: Clip, plan: (Time) throws -> MusicRemixPlan) {
        var p = Project(name: "Remix")
        let song = MediaItem(name: "Song", kind: .audio, fileName: "song.m4a", duration: s(64.5), hasAudio: true)
        let video = MediaItem(name: "clip", kind: .video, fileName: "clip.mov", duration: s(60), width: 1920, height: 1080,
                              frameRate: .fps30, hasAudio: false)
        p.media = [song, video]
        let v = try p.insert(media: video.id, inTrack: p.tracks[0].id, at: .zero)
        try p.trimEnd(v.id, to: s(32))
        var clip = try p.insert(media: song.id, inTrack: p.tracks[1].id, at: s(2))
        p.tracks[1].clips[0].volume = 0.5
        clip = p.clip(clip.id)!
        let signal = self.signal, grid = self.grid
        return (p, clip, { try MusicRemixer.plan(signal, grid: grid, target: $0) })
    }

    func testRemixReplacesTheClipWithGroupedCrossfadedPieces() throws {
        var (p, song, plan) = try makeRemixProject()
        let range = try p.musicRemixRange(of: song.id, target: .videoEnd)
        XCTAssertEqual(range, TimeRange(start: s(2), duration: s(30)))
        let remix = try plan(range.duration)
        let ids = try p.applyMusicRemix(remix, to: song.id)
        XCTAssertEqual(p.problems(), [])
        XCTAssertNil(p.clip(song.id))
        let pieces = ids.compactMap { p.clip($0) }
        XCTAssertEqual(pieces.count, remix.segments.count)
        XCTAssertGreaterThan(pieces.count, 1)
        XCTAssertEqual(pieces.first?.start, s(2))
        XCTAssertEqual(pieces.last!.end.seconds, 32, accuracy: 0.5 + 1 / 30)
        for (a, b) in zip(pieces, pieces.dropFirst()) {
            XCTAssertEqual(a.end, b.start)
            XCTAssertEqual(b.transitionIn?.kind, .crossDissolve)
            XCTAssertEqual(b.transitionIn?.duration, FrameRate.fps30.frame)
        }
        XCTAssertNil(pieces[0].transitionIn)
        XCTAssertEqual(Set(pieces.map(\.groupID)).count, 1)
        XCTAssertNotNil(pieces[0].groupID)
        XCTAssertTrue(pieces.allSatisfy { $0.volume == 0.5 && $0.mediaID == song.mediaID })
        for (piece, segment) in zip(pieces, remix.segments) {
            XCTAssertEqual(piece.sourceStart, segment.sourceStart)
            XCTAssertEqual(piece.duration.seconds, segment.duration.seconds, accuracy: 1 / 30 + 1e-6)
        }

        // Remixed again from any piece: the whole earlier remix goes, the same song stays.
        let source = try p.musicRemixSource(of: ids[1])
        XCTAssertTrue(source.isRemix)
        XCTAssertEqual(source.clipIDs, ids)
        let longer = try p.musicRemixRange(of: ids[1], target: .endingAt(s(50)))
        XCTAssertEqual(longer, TimeRange(start: s(2), duration: s(48)))
        let again = try p.applyMusicRemix(try plan(longer.duration), to: ids[1], crossfade: .beat)
        XCTAssertEqual(p.problems(), [])
        XCTAssertTrue(ids.allSatisfy { p.clip($0) == nil })
        XCTAssertEqual(p.tracks[1].clips.map(\.id), again)
        XCTAssertEqual(p.clip(again[1])?.transitionIn?.duration, FrameRate.fps30.floor(s(0.5)))
        XCTAssertEqual(p.clip(again.last!)!.end.seconds, 50, accuracy: 0.5 + 1 / 30)
    }

    func testRemixBetweenTheMarksAndWithoutCrossfades() throws {
        var (p, song, plan) = try makeRemixProject()
        p.inPoint = s(10); p.outPoint = s(35)
        let range = try p.musicRemixRange(of: song.id, target: .marks)
        XCTAssertEqual(range, TimeRange(start: s(10), duration: s(25)))
        let ids = try p.applyMusicRemix(try plan(range.duration), to: song.id, at: range.start, crossfade: .none)
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(p.clip(ids[0])?.start, s(10))
        XCTAssertTrue(ids.allSatisfy { p.clip($0)?.transitionIn == nil })
    }

    func testRemixRefusals() throws {
        var (p, song, plan) = try makeRemixProject()
        // Something in the way on the track.
        let other = try p.insert(media: song.mediaID, inTrack: p.tracks[1].id, at: s(80))
        let before = p
        XCTAssertThrowsError(try p.applyMusicRemix(try plan(s(100)), to: song.id)) {
            XCTAssertEqual($0 as? MusicRemixError, .noRoom)
        }
        XCTAssertEqual(p, before)
        XCTAssertThrowsError(try p.musicRemixRange(of: song.id, target: .marks)) {
            XCTAssertEqual($0 as? MusicRemixError, .noTarget)
        }
        XCTAssertThrowsError(try p.musicRemixRange(of: song.id, target: .endingAt(s(1)))) {
            XCTAssertEqual($0 as? MusicRemixError, .noTarget)
        }
        // The picture isn't music; a sped-up clip isn't either.
        XCTAssertThrowsError(try p.musicRemixSource(of: p.tracks[0].clips[0].id)) {
            XCTAssertEqual($0 as? MusicRemixError, .notMusic)
        }
        try p.setSpeed(other.id, 2)
        XCTAssertThrowsError(try p.musicRemixSource(of: other.id)) { XCTAssertEqual($0 as? MusicRemixError, .notMusic) }
        // A video's own sound, linked to its picture.
        var (q, video, _, _, v1, _) = makeProject()
        _ = try q.insert(media: video, inTrack: v1, at: .zero)
        let sound = q.tracks.first { $0.kind == .audio }!.clips[0]
        XCTAssertThrowsError(try q.musicRemixSource(of: sound.id)) { XCTAssertEqual($0 as? MusicRemixError, .linkedToPicture) }
    }

    func testProjectsWithARemixSaveAndOpen() throws {
        var (p, song, plan) = try makeRemixProject()
        _ = try p.applyMusicRemix(try plan(s(30)), to: song.id)
        let back = try ProjectFile.decode(ProjectFile.encode(p))
        XCTAssertEqual(back, p)
        XCTAssertEqual(try JSONDecoder().decode(MusicRemixPlan.self, from: JSONEncoder().encode(try plan(s(30)))), try plan(s(30)))
    }
}
