import XCTest
@testable import EditorCore

final class MarkTests: XCTestCase {
    func testMarkedRange() throws {
        var (p, _, _) = strip([(0, 10, 0)])
        XCTAssertNil(p.markedRange)
        p.setInPoint(s(2.01))
        XCTAssertEqual(p.inPoint, s(2))
        XCTAssertEqual(p.markedRange, TimeRange(start: s(2), end: s(10)))
        p.setOutPoint(s(5))
        XCTAssertEqual(p.markedRange, TimeRange(start: s(2), end: s(5)))
        // An in mark after the out mark drops the out mark, and the other way round.
        p.setInPoint(s(6))
        XCTAssertNil(p.outPoint)
        p.setOutPoint(s(3))
        XCTAssertNil(p.inPoint)
        XCTAssertEqual(p.markedRange, TimeRange(start: .zero, end: s(3)))
        p.clearInOut()
        XCTAssertNil(p.markedRange)
        let clip = p.tracks[0].clips[0]
        try p.markClip(clip.id)
        XCTAssertEqual(p.markedRange, clip.range)
        XCTAssertEqual(ExportRange.range(p.markedRange!).resolve(in: p), clip.range)
    }

    func testOldProjectsHaveNoMarksAndMarksAreSaved() throws {
        var (p, video, _, _, _, _) = makeProject()
        let old = try JSONSerialization.jsonObject(with: ProjectFile.encode(p)) as! [String: Any]
        var stripped = old
        stripped["inPoint"] = nil; stripped["outPoint"] = nil; stripped["sourceMarks"] = nil
        let decoded = try ProjectFile.decode(JSONSerialization.data(withJSONObject: stripped))
        XCTAssertNil(decoded.inPoint)
        XCTAssertEqual(decoded.sourceMarks, [])
        XCTAssertEqual(decoded, p)
        p.setInPoint(s(1)); p.setOutPoint(s(3))
        try p.setSourceIn(video, s(2))
        XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(p)), p)
    }

    // MARK: Lift and extract

    func testLiftLeavesAGapOnLinkedTracks() throws {
        var (p, ids, sounds) = strip([(0, 10, 0)])
        XCTAssertThrowsError(try p.lift()) { XCTAssertEqual($0 as? EditError, .noMarks) }
        p.setInPoint(s(2)); p.setOutPoint(s(5))
        // Only V1 asked for: the linked sound on A1 is cut too, so the two stay together.
        try p.lift(tracks: [p.tracks[0].id])
        XCTAssertEqual(p.tracks[0].clips.map(\.range), [TimeRange(start: .zero, end: s(2)), TimeRange(start: s(5), end: s(10))])
        XCTAssertEqual(p.tracks[1].clips.map(\.range), p.tracks[0].clips.map(\.range))
        XCTAssertEqual(p.tracks[0].clips[1].sourceStart, s(5))
        XCTAssertEqual(p.linkedClips(of: ids[0]).map(\.id), [ids[0], sounds[0]])
        XCTAssertEqual(p.linkedClips(of: p.tracks[0].clips[1].id).count, 2)
        XCTAssertEqual(p.problems(), [])
    }

    func testExtractClosesTheGap() throws {
        var (p, _, _) = strip([(0, 6, 0), (6, 4, 0)])
        p.setInPoint(s(4)); p.setOutPoint(s(7))
        let removed = try p.extract()
        XCTAssertEqual(removed, TimeRange(start: s(4), end: s(7)))
        for t in 0...1 {
            XCTAssertEqual(p.tracks[t].clips.map(\.range),
                           [TimeRange(start: .zero, end: s(4)), TimeRange(start: s(4), end: s(7))])
        }
        XCTAssertEqual(p.tracks[0].clips[1].sourceStart, s(1))
        XCTAssertEqual(p.duration, s(7))
        XCTAssertEqual(p.problems(), [])
    }

    func testLiftSkipsLockedTracksAndRefusesLockedPartners() throws {
        var (p, _, audio, _, _, a1) = makeProject()
        try p.insert(media: audio, inTrack: a1, at: .zero, linkSound: false)
        let v2 = p.addTrack(.video)
        p.tracks[0].clips.append(Clip(mediaID: p.media[0].id, start: .zero, duration: s(10)))
        p.tracks[p.tracks.firstIndex { $0.kind == .audio }!].locked = true
        p.setInPoint(s(2)); p.setOutPoint(s(4))
        try p.extract()
        XCTAssertEqual(p.tracks[0].clips.map(\.range), [TimeRange(start: .zero, end: s(2)), TimeRange(start: s(2), end: s(8))])
        XCTAssertEqual(p.audioTracks[0].clips.map(\.range), [TimeRange(start: .zero, end: s(60))])
        _ = v2
        // A linked clip whose partner is on a locked track: refused.
        var (q, _, _) = strip([(0, 10, 0)])
        q.tracks[1].locked = true
        q.setInPoint(s(1)); q.setOutPoint(s(2))
        let before = q
        XCTAssertThrowsError(try q.lift()) { XCTAssertEqual($0 as? EditError, .trackLocked) }
        XCTAssertThrowsError(try q.lift(tracks: [q.tracks[1].id])) { XCTAssertEqual($0 as? EditError, .trackLocked) }
        XCTAssertEqual(q, before)
    }

    // MARK: Source marks and three-point edits

    func testSourceMarks() throws {
        var (p, video, _, image, _, _) = makeProject()
        XCTAssertEqual(p.sourceRange(of: video), TimeRange(start: .zero, end: s(10)))
        try p.setSourceIn(video, s(2))
        try p.setSourceOut(video, s(12))
        XCTAssertEqual(p.sourceRange(of: video), TimeRange(start: s(2), end: s(10)))
        try p.setSourceOut(video, s(1))   // before the in mark: the in mark goes
        XCTAssertEqual(p.sourceRange(of: video), TimeRange(start: .zero, end: s(1)))
        p.clearSourceMarks(video)
        XCTAssertEqual(p.sourceMarks, [])
        XCTAssertThrowsError(try p.setSourceIn(image, s(1))) { XCTAssertEqual($0 as? EditError, .wrongTrackKind) }
        XCTAssertThrowsError(try p.setSourceIn(UUID(), s(1))) { XCTAssertEqual($0 as? EditError, .noSuchMedia) }
        XCTAssertNil(p.sourceRange(of: image))
    }

    func testInsertAndOverwriteTheMarkedPart() throws {
        var (p, video, _, _, v1, a1) = makeProject()
        try p.setSourceIn(video, s(2)); try p.setSourceOut(video, s(5))
        let placed = try p.sourceEdit(media: video, mode: .overwrite, at: s(1), videoTrack: v1, audioTrack: a1)
        XCTAssertEqual(placed.count, 2)
        XCTAssertEqual(placed[0].range, TimeRange(start: s(1), end: s(4)))
        XCTAssertEqual(placed[0].sourceStart, s(2))
        XCTAssertNotNil(placed[0].linkID)
        XCTAssertEqual(p.linkedSound(of: placed[0])?.id, placed[1].id)
        // Inserted at 2: cuts the first one there, the rest moves 3 s later, on both tracks.
        let second = try p.sourceEdit(media: video, mode: .insert, at: s(2), videoTrack: v1, audioTrack: a1)
        for t in 0...1 {
            XCTAssertEqual(p.tracks[t].clips.map(\.range), [TimeRange(start: s(1), end: s(2)), TimeRange(start: s(2), end: s(5)),
                                                            TimeRange(start: s(5), end: s(7))])
        }
        XCTAssertEqual(p.clip(second[0].id)?.sourceStart, s(2))
        XCTAssertEqual(p.tracks[0].clips[2].sourceStart, s(3))
        // Overwrite at the in mark, over the middle.
        p.setInPoint(s(3))
        try p.sourceEdit(media: video, mode: .overwrite, at: .zero, videoTrack: v1, audioTrack: a1)
        XCTAssertEqual(p.tracks[0].clips.map(\.range), [TimeRange(start: s(1), end: s(2)), TimeRange(start: s(2), end: s(3)),
                                                        TimeRange(start: s(3), end: s(6)), TimeRange(start: s(6), end: s(7))])
        XCTAssertEqual(p.problems(), [])
    }

    func testThreePointEditTargets() throws {
        var (p, video, audio, image, v1, a1) = makeProject()
        // Video only: the picture alone, silent.
        let picture = try p.sourceEdit(media: video, mode: .overwrite, at: .zero, videoTrack: v1, audioTrack: nil)
        XCTAssertEqual(picture.count, 1)
        XCTAssertTrue(picture[0].muted)
        XCTAssertNil(picture[0].linkID)
        XCTAssertTrue(p.tracks[1].clips.isEmpty)
        // Sound only.
        let sound = try p.sourceEdit(media: video, mode: .overwrite, at: s(20), videoTrack: nil, audioTrack: a1)
        XCTAssertEqual(p.locate(sound[0].id)?.track, 1)
        XCTAssertTrue(p.playsOwnSound(sound[0]))
        // A sound file needs an audio track; a picture a video track.
        XCTAssertThrowsError(try p.sourceEdit(media: audio, mode: .insert, at: .zero, videoTrack: v1, audioTrack: nil)) {
            XCTAssertEqual($0 as? EditError, .noSuchTrack)
        }
        let still = try p.sourceEdit(media: image, mode: .insert, at: s(40), videoTrack: v1, audioTrack: a1)
        XCTAssertEqual(still.count, 1)
        XCTAssertEqual(still[0].duration, Project.stillDuration)
        XCTAssertThrowsError(try p.sourceEdit(media: video, mode: .insert, at: .zero, videoTrack: a1, audioTrack: nil)) {
            XCTAssertEqual($0 as? EditError, .wrongTrackKind)
        }
        p.tracks[0].locked = true
        XCTAssertThrowsError(try p.sourceEdit(media: video, mode: .insert, at: .zero, videoTrack: v1, audioTrack: a1)) {
            XCTAssertEqual($0 as? EditError, .trackLocked)
        }
        XCTAssertEqual(p.problems(), [])
    }

    func testBacktimingAndTimelineLength() throws {
        var (p, video, _, _, v1, a1) = makeProject()
        try p.setSourceIn(video, s(2)); try p.setSourceOut(video, s(5))
        p.setOutPoint(s(10))
        let back = try p.sourceEdit(media: video, mode: .overwrite, at: .zero, videoTrack: v1, audioTrack: a1)
        XCTAssertEqual(back[0].range, TimeRange(start: s(7), end: s(10)))
        // In and out on the timeline, only an in mark in the source: the timeline's length.
        var (q, qv, _, _, qv1, qa1) = makeProject()
        try q.setSourceIn(qv, s(2))
        q.setInPoint(s(1)); q.setOutPoint(s(5))
        let fill = try q.sourceEdit(media: qv, mode: .overwrite, at: .zero, videoTrack: qv1, audioTrack: qa1)
        XCTAssertEqual(fill[0].range, TimeRange(start: s(1), end: s(5)))
        XCTAssertEqual(fill[0].sourceStart, s(2))
        XCTAssertEqual(fill[0].speed, 1)
    }

    func testFitToFillChangesSpeed() throws {
        var (p, video, _, _, v1, a1) = makeProject()
        try p.setSourceIn(video, s(2)); try p.setSourceOut(video, s(5))
        XCTAssertThrowsError(try p.sourceEdit(media: video, mode: .overwrite, at: .zero, videoTrack: v1, audioTrack: a1,
                                              fitToFill: true)) { XCTAssertEqual($0 as? EditError, .noMarks) }
        p.setInPoint(s(1)); p.setOutPoint(s(7))
        let placed = try p.sourceEdit(media: video, mode: .overwrite, at: .zero, videoTrack: v1, audioTrack: a1, fitToFill: true)
        XCTAssertEqual(placed[0].range, TimeRange(start: s(1), end: s(7)))
        XCTAssertEqual(placed[0].speed, 0.5, accuracy: 1e-9)
        XCTAssertEqual(placed[1].speed, placed[0].speed)
        XCTAssertEqual(placed[0].sourceStart, s(2))
        XCTAssertEqual(abs((placed[0].sourceRange.end - s(5)).flicks), 0, accuracy: 2)
        XCTAssertEqual(p.problems(), [])
        // A speed outside the range is refused.
        p.setOutPoint(s(1) + p.settings.frameRate.frame)
        XCTAssertThrowsError(try p.sourceEdit(media: video, mode: .overwrite, at: .zero, videoTrack: v1, audioTrack: a1,
                                              fitToFill: true)) { XCTAssertEqual($0 as? EditError, .outOfRange) }
    }
}

final class DuckingTests: XCTestCase {
    /// 10 s of sound at 1 kHz: loud from 2 to 4 s and from 6 to 6.2 s, near silence elsewhere.
    func voice() -> Waveform {
        var b = WaveformBuilder(sampleRate: 1000, channels: 1, samplesPerPeak: 10)
        b.append((0..<10_000).map { i -> Float in
            let t = Double(i) / 1000
            return (t >= 2 && t < 4) || (t >= 6 && t < 6.2) ? 0.8 : 0.001
        })
        return b.finish()
    }

    func testPeak() {
        let w = voice()
        XCTAssertEqual(w.peak(in: TimeRange(start: s(2.5), duration: s(0.02))), Float(102) / 127, accuracy: 0.01)
        XCTAssertLessThan(w.peak(in: TimeRange(start: s(1), duration: s(0.5))), 0.01)
        XCTAssertEqual(w.peak(in: TimeRange(start: s(20), duration: s(1))), 0)
    }

    func testSpeechRegionsWithHysteresisAndHold() {
        let settings = DuckingSettings(threshold: -20, hysteresis: 6, hold: s(0.3), attack: s(0.2), release: s(0.4),
                                       minimumSpeech: s(0.15))
        // dB every 0.1 s: loud 1–2 s, a dip to −23 (above threshold − hysteresis) at 1.5, a short pause at 2–2.2,
        // then a click at 4 s (too short), then speech 5–6.
        var levels = [Double](repeating: -60, count: 80)
        for i in 10..<20 { levels[i] = -10 }
        levels[15] = -23
        for i in 22..<25 { levels[i] = -10 }
        levels[40] = -5
        for i in 50..<60 { levels[i] = -10 }
        let regions = Ducking.speechRegions(levels: levels, start: .zero, step: s(0.1), settings: settings, frameRate: .fps30)
        XCTAssertEqual(regions, [TimeRange(start: s(1), end: s(2.8)), TimeRange(start: s(5), end: s(6.3))])
        XCTAssertEqual(Ducking.gain(at: s(0.5), regions: regions, settings: settings), 1)
        XCTAssertEqual(Ducking.gain(at: s(0.9), regions: regions, settings: settings), (1 + settings.duckedGain) / 2, accuracy: 1e-6)
        XCTAssertEqual(Ducking.gain(at: s(2), regions: regions, settings: settings), settings.duckedGain, accuracy: 1e-9)
        XCTAssertEqual(Ducking.gain(at: s(3.0), regions: regions, settings: settings), (1 + settings.duckedGain) / 2, accuracy: 1e-6)
        XCTAssertEqual(DuckingSettings(amount: 20).duckedGain, 0.1, accuracy: 1e-9)
    }

    func testAutoDuckWritesKeyframesOnTheMusic() throws {
        var (p, _, audio, _, _, a1) = makeProject()
        let voiceItem = MediaItem(name: "voice", kind: .audio, fileName: "v.m4a", duration: s(10), hasAudio: true)
        p.media.append(voiceItem)
        try p.insert(media: voiceItem.id, inTrack: a1, at: .zero)
        let a2 = p.addTrack(.audio)
        let music = try p.insert(media: audio, inTrack: a2, at: .zero)
        // The music already fades from 1 to 0.5 between 0.5 and 9 s, eased.
        try p.setKeyframe(.volume, of: music.id, at: s(0.5), value: 1, easing: .easeInOut)
        try p.setKeyframe(.volume, of: music.id, at: s(9), value: 0.5)
        let before = p.clip(music.id)!
        let settings = DuckingSettings(amount: 12, threshold: -30, hold: s(0.3), attack: s(0.25), release: s(0.5))
        let regions = try p.autoDuck(dialogueTrack: a1, musicTrack: a2, waveforms: [voiceItem.id: voice()], settings: settings)
        XCTAssertEqual(regions.count, 2)
        let frame = p.settings.frameRate.frame
        XCTAssertLessThanOrEqual(abs((regions[0].start - s(2)).flicks), frame.flicks)
        XCTAssertLessThanOrEqual(abs((regions[0].end - s(4.3)).flicks), 2 * frame.flicks)
        let after = p.clip(music.id)!
        // Under speech: the old curve, 12 dB down; away from it, as before.
        for t in [2.5, 3.5, 6.1] {
            XCTAssertEqual(after.volume(at: s(t)), before.volume(at: s(t)) * settings.duckedGain, accuracy: 0.03, "\(t)")
        }
        for t in [0.5, 1.0, 5.0, 8.0, 9.5] {
            XCTAssertEqual(after.volume(at: s(t)), before.volume(at: s(t)), accuracy: 0.03, "\(t)")
        }
        // The keyframes outside the ducked windows are still there, easing and all.
        XCTAssertTrue(after.keyframes.volume.contains(before.keyframes.volume[0]))
        XCTAssertTrue(after.keyframes.volume.contains(before.keyframes.volume[1]))
        XCTAssertEqual(p.problems(), [])
        // The dialogue's own clip isn't touched.
        XCTAssertEqual(p.tracks[1].clips[0].keyframes.volume, [])
    }

    func testAutoDuckRefusals() throws {
        var (p, _, audio, _, _, a1) = makeProject()
        try p.insert(media: audio, inTrack: a1, at: .zero)
        let a2 = p.addTrack(.audio)
        try p.insert(media: audio, inTrack: a2, at: .zero)
        // No waveform: no speech, nothing changes.
        let before = p
        XCTAssertEqual(try p.autoDuck(dialogueTrack: a1, musicTrack: a2, waveforms: [:]), [])
        XCTAssertEqual(p, before)
        XCTAssertThrowsError(try p.autoDuck(dialogueTrack: a1, musicTrack: a1, waveforms: [:])) {
            XCTAssertEqual($0 as? EditError, .noSuchTrack)
        }
        p.tracks[2].locked = true
        XCTAssertThrowsError(try p.autoDuck(dialogueTrack: a1, musicTrack: a2, waveforms: [:])) {
            XCTAssertEqual($0 as? EditError, .trackLocked)
        }
    }
}
