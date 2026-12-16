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
