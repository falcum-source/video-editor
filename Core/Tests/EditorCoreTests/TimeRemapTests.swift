import XCTest
@testable import EditorCore

/// Speed ramps, reverse and freeze frames (TimeRemap.swift).
final class TimeRemapTests: XCTestCase {
    /// A clip of the 10 s video at 0 with a ramp set straight on it (no edit rules).
    func rampClip(_ keys: [SpeedKey], duration: Time = s(4), sourceStart: Time = s(1)) -> Clip {
        var clip = Clip(mediaID: UUID(), start: s(2), duration: duration, sourceStart: sourceStart)
        clip.speedRamp = keys
        return clip
    }

    /// Simpson's rule over the clip's own speed curve, as a check of the closed forms.
    func numericOffset(_ clip: Clip, to t: Time) -> Double {
        let n = 2000
        let h = Double(t.flicks) / Double(n)
        var sum = 0.0
        for i in 0...n {
            let w: Double = i == 0 || i == n ? 1 : (i % 2 == 1 ? 4 : 2)
            sum += w * clip.speed(atClipTime: Time(flicks: Int64((Double(i) * h).rounded())))
        }
        return sum * h / 3
    }

    func testIntegralMatchesTheCurve() {
        // Linear 1× → 3× over 2 s: 4 s of media in 2 s; 1.5 s in the first second.
        let linear = rampClip([SpeedKey(time: .zero, speed: 1, easing: .linear), SpeedKey(time: s(2), speed: 3)])
        XCTAssertEqual(linear.sourceOffset(atClipTime: s(2)).seconds, 4, accuracy: 1e-6)
        XCTAssertEqual(linear.sourceOffset(atClipTime: s(1)).seconds, 1.5, accuracy: 1e-6)
        // Holds before the first key and after the last.
        XCTAssertEqual(linear.sourceOffset(atClipTime: s(3)).seconds, 7, accuracy: 1e-6)
        XCTAssertEqual(linear.sourceOffset(atClipTime: s(-1)).seconds, -1, accuracy: 1e-6)
        XCTAssertEqual(linear.sourceDuration.seconds, 4 + 2 * 3, accuracy: 1e-6)

        let hold = rampClip([SpeedKey(time: .zero, speed: 2, easing: .hold), SpeedKey(time: s(1), speed: 0.5)])
        XCTAssertEqual(hold.sourceOffset(atClipTime: s(1)).seconds, 2, accuracy: 1e-9)
        XCTAssertEqual(hold.sourceOffset(atClipTime: s(3)).seconds, 3, accuracy: 1e-9)
        for easing in Easing.allCases + [Easing.cubicBezier(x1: 0.7, y1: 0, x2: 0.3, y2: 1), .cubicBezier(x1: 0.5, y1: -1, x2: 0.5, y2: 2)] {
            let clip = rampClip([SpeedKey(time: s(0.5), speed: 0.25, easing: easing), SpeedKey(time: s(1.5), speed: 6, easing: easing),
                                 SpeedKey(time: s(3), speed: 1)])
            // A hold jumps: checked exactly below rather than against the numeric sum.
            for t in [s(0.3), s(0.9), s(1.5), s(2.2), s(4)] where easing != .hold {
                XCTAssertEqual(Double(clip.sourceOffset(atClipTime: t).flicks), numericOffset(clip, to: t),
                               accuracy: 2000, "\(easing) at \(t.seconds)")
            }
            // Every shape stays between its keys' speeds.
            for i in 0...100 {
                let v = clip.speed(atClipTime: Time(seconds: 0.5 + Double(i) / 100))
                XCTAssertTrue(v >= 0.25 - 1e-9 && v <= 6 + 1e-9, "\(easing)")
            }
        }
    }

    func testInverse() {
        for easing in Easing.allCases + [Easing.cubicBezier(x1: 0.7, y1: 0, x2: 0.3, y2: 1), .cubicBezier(x1: 0.5, y1: -1, x2: 0.5, y2: 2)] {
            let clip = rampClip([SpeedKey(time: s(0.4), speed: 0.1, easing: easing), SpeedKey(time: s(1), speed: 20, easing: .easeInOut),
                                 SpeedKey(time: s(2.5), speed: 0.5)])
            for i in -20...60 {
                let t = Time(seconds: Double(i) / 10)
                let back = clip.clipTime(atSourceOffset: clip.sourceOffset(atClipTime: t))
                // Within a flick or so of media at 20×.
                XCTAssertLessThanOrEqual(abs((back - t).flicks), 4, "\(easing) \(t.seconds)")
            }
        }
        // Without a ramp, the plain speed.
        var plain = Clip(mediaID: UUID(), start: .zero, duration: s(2), speed: 2)
        XCTAssertEqual(plain.clipTime(atSourceOffset: s(4)), s(2))
        plain.freeze = true
        XCTAssertEqual(plain.sourceDuration, .zero)
    }

    func testTimelineTimeOfAMediaMoment() {
        var clip = rampClip([SpeedKey(time: .zero, speed: 0.5, easing: .easeInOut), SpeedKey(time: s(2), speed: 4)])
        for reversed in [false, true] {
            clip.reversed = reversed
            for i in 0..<40 {
                let t = clip.start + Time(seconds: Double(i) / 10)
                XCTAssertLessThanOrEqual(abs((clip.timelineTime(atSource: clip.sourceTime(at: t)) - t).flicks), 4)
            }
        }
    }

    func testReversedRunsBackwards() {
        let (p0, video, _, _, v1, _) = makeProject()
        var p = p0
        let clip = try! p.insert(media: video, inTrack: v1, at: .zero, linkSound: false)
        try! p.trimEnd(clip.id, to: s(4))
        try! p.trimStart(clip.id, to: s(1))   // media 1…4 s, on the timeline 1…4 s
        try! p.setReversed(clip.id, true)
        let c = p.clip(clip.id)!
        XCTAssertEqual(c.sourceRange, TimeRange(start: s(1), end: s(4)))
        XCTAssertEqual(c.sourceTime(at: s(1)), s(4))
        XCTAssertEqual(c.sourceTime(at: s(3)), s(2))
        // Split: the first half plays the later part, the second the earlier one, the picture unchanged.
        let before = (0..<30).map { c.sourceTime(at: s(1) + Time(seconds: Double($0) / 10)) }
        let halves = try! p.split(clip.id, at: s(2.5))
        let l = p.clip(halves.left)!, r = p.clip(halves.right)!
        XCTAssertEqual(l.sourceRange, TimeRange(start: s(2.5), end: s(4)))
        XCTAssertEqual(r.sourceRange, TimeRange(start: s(1), end: s(2.5)))
        let after = (0..<30).map { i -> Time in
            let t = s(1) + Time(seconds: Double(i) / 10)
            return (t < s(2.5) ? l : r).sourceTime(at: t)
        }
        XCTAssertEqual(before, after)
        // Trimming the end of the reversed clip later shows earlier media, down to the media's start.
        try! p.trimEnd(r.id, to: s(9))
        let longer = p.clip(r.id)!
        XCTAssertEqual(longer.end, s(5))
        XCTAssertEqual(longer.sourceStart, .zero)
        XCTAssertEqual(longer.sourceTime(at: s(2.5)), s(2.5))
        // Its start can go back as far as the media has later moments (up to 10 s: 6 s more than the 4 s shown).
        try! p.trimStart(l.id, to: s(-20))
        let earlier = p.clip(l.id)!
        XCTAssertEqual(earlier.start, .zero)   // stopped by the timeline's start
        XCTAssertEqual(earlier.sourceTime(at: .zero), s(5))
        XCTAssertEqual(p.problems(), [])
    }

    func testSplitAndTrimKeepTheCurve() throws {
        for reversed in [false, true] {
            let (p0, video, _, _, v1, _) = makeProject()
            var p = p0
            let clip = try p.insert(media: video, inTrack: v1, at: .zero)
            try p.setReversed(clip.id, reversed)
            try p.setSpeedRamp(clip.id, [SpeedKey(time: s(1), speed: 0.5, easing: .easeInOut), SpeedKey(time: s(3), speed: 3, easing: .linear),
                                         SpeedKey(time: s(4), speed: 1)])
            let ramped = p.clip(clip.id)!
            XCTAssertEqual(p.problems(), [])
            let times = (1..<Int(ramped.duration.seconds * 10)).map { Time(seconds: Double($0) / 10) }
            let before = times.map { ramped.sourceTime(at: $0) }
            let halves = try p.split(clip.id, at: s(2))
            let l = p.clip(halves.left)!, r = p.clip(halves.right)!
            let after = times.map { ($0 < s(2) ? l : r).sourceTime(at: $0) }
            for (a, b) in zip(before, after) { XCTAssertLessThanOrEqual(abs((a - b).flicks), 8, "reversed \(reversed)") }
            XCTAssertEqual(l.sourceDuration + r.sourceDuration, ramped.sourceDuration, accuracy: 8)
            // The linked sound was cut the same way.
            XCTAssertEqual(p.linkProblems(), [])
            // Trimming the right half's start and putting it back leaves the curve where it was.
            try p.trimStart(r.id, to: s(2.5))
            try p.trimStart(r.id, to: s(2))
            let back = p.clip(r.id)!
            for t in times where t >= s(2) { XCTAssertLessThanOrEqual(abs((back.sourceTime(at: t) - r.sourceTime(at: t)).flicks), 16) }
            XCTAssertEqual(p.problems(), [])
        }
    }

    func testSetSpeedRampKeepsTheMediaAndTheKeysOnThePicture() throws {
        let (p0, video, _, _, v1, _) = makeProject()
        var p = p0
        let clip = try p.insert(media: video, inTrack: v1, at: .zero)
        let shownAt3 = clip.sourceTime(at: s(3))
        let done = try p.setSpeedRamp(clip.id, [SpeedKey(time: .zero, speed: 2, easing: .easeInOut), SpeedKey(time: s(3), speed: 0.25, easing: .linear)])
        // Same piece of the media.
        XCTAssertEqual(done.sourceStart, .zero)
        XCTAssertEqual(done.sourceDuration.seconds, 10, accuracy: 0.05)
        // The key put at 3 s is still on the picture that was there.
        let key = done.speedRamp![1]
        XCTAssertLessThanOrEqual(abs((done.sourceTime(at: done.start + key.time) - shownAt3).flicks), 8)
        XCTAssertEqual(done.speed(atClipTime: key.time), 0.25, accuracy: 1e-9)
        // Linked sound in step.
        let sound = p.linkedSound(of: done)!
        XCTAssertEqual(sound.speedRamp, done.speedRamp)
        XCTAssertEqual(sound.range, done.range)
        XCTAssertEqual(p.problems(), [])
        // Clearing goes back to the steady speed, same piece.
        let cleared = try p.clearSpeedRamp(clip.id)
        XCTAssertNil(cleared.speedRamp)
        XCTAssertEqual(cleared.duration, s(10))
        XCTAssertNil(p.linkedSound(of: cleared)!.speedRamp)
        // setSpeed also clears it.
        try p.setSpeedRamp(clip.id, [SpeedKey(time: s(1), speed: 4)])
        XCTAssertEqual(p.clip(clip.id)!.duration.seconds, 2.5, accuracy: 0.04)
        let fast = try p.setSpeed(clip.id, 2)
        XCTAssertNil(fast.speedRamp)
        XCTAssertEqual(fast.duration, s(5))
        // Speeds are kept in range; bad numbers refused.
        XCTAssertThrowsError(try p.setSpeedRamp(clip.id, [SpeedKey(time: .zero, speed: .nan)]))
        let clamped = try p.setSpeedRamp(clip.id, [SpeedKey(time: .zero, speed: 100), SpeedKey(time: s(1), speed: 0)])
        XCTAssertEqual(clamped.speedRamp!.map(\.speed), [20, 0.05])
        XCTAssertEqual(p.problems(), [])
    }

    func testRampLongerThanTheTimelinePushesLaterClips() throws {
        let (p0, video, _, _, v1, _) = makeProject()
        var p = p0
        let a = try p.insert(media: video, inTrack: v1, at: .zero)
        let b = try p.insert(media: video, inTrack: v1, at: s(10))
        try p.setSpeedRamp(a.id, [SpeedKey(time: .zero, speed: 0.5)])
        XCTAssertEqual(p.clip(a.id)!.duration, s(20))
        XCTAssertEqual(p.clip(b.id)!.start, s(20))
        XCTAssertEqual(p.linkedSound(of: p.clip(b.id)!)!.start, s(20))
        XCTAssertEqual(p.problems(), [])
    }

    func testPresets() throws {
        for preset in SpeedRampPreset.allCases {
            let (p0, video, _, _, v1, _) = makeProject()
            var p = p0
            let clip = try p.insert(media: video, inTrack: v1, at: .zero)
            let hitShown = clip.sourceTime(at: s(4))
            let done = try p.applySpeedRampPreset(preset, to: clip.id, at: s(4))
            XCTAssertEqual(p.problems(), [], "\(preset)")
            // Within a frame at the fastest speed (the length is whole frames).
            XCTAssertEqual(done.sourceDuration.seconds, 10, accuracy: done.speedBounds.upperBound / 30, "\(preset)")
            XCTAssertNotNil(p.linkedSound(of: done)!.speedRamp)
            switch preset {
            case .rampUp:
                XCTAssertEqual(done.speed(atClipTime: .zero), 1, accuracy: 1e-9)
                XCTAssertEqual(done.speed(atClipTime: done.duration), 3, accuracy: 0.01)
            case .rampDown:
                XCTAssertEqual(done.speed(atClipTime: .zero), 3, accuracy: 1e-9)
            case .speedUpMiddle:
                XCTAssertEqual(done.speed(atClipTime: done.duration.scaled(by: 0.5)), 4, accuracy: 1e-9)
            case .slowMoHit:
                // The slowest point is on the moment that was under the playhead.
                let hit = done.timelineTime(atSource: hitShown)
                XCTAssertEqual(done.speed(atClipTime: hit - done.start), 0.25, accuracy: 1e-6)
                XCTAssertEqual(done.speed(atClipTime: .zero), 2.5, accuracy: 1e-6)
                XCTAssertEqual(done.speedBounds.lowerBound, 0.25, accuracy: 1e-9)
            }
        }
    }

    func testFreezeFrame() throws {
        let (p0, video, _, _, v1, a1) = makeProject()
        var p = p0
        let clip = try p.insert(media: video, inTrack: v1, at: .zero)
        let later = try p.insert(media: video, inTrack: v1, at: s(10))
        try p.adjust(clip.id) { $0.color.exposure = 1 }
        let still = try p.freezeFrame(at: s(3), duration: s(2))
        XCTAssertTrue(still.freeze)
        XCTAssertEqual(still.range, TimeRange(start: s(3), duration: s(2)))
        XCTAssertEqual(still.sourceStart, s(3))
        XCTAssertEqual(still.sourceTime(at: s(4.5)), s(3))
        XCTAssertEqual(still.color.exposure, 1)
        XCTAssertNil(still.linkID)
        XCTAssertFalse(p.hasSound(still))
        XCTAssertFalse(p.playsOwnSound(still))
        let v = p.track(v1)!.clips, a = p.track(a1)!.clips
        XCTAssertEqual(v.map(\.range), [TimeRange(start: .zero, end: s(3)), still.range, TimeRange(start: s(5), end: s(12)),
                                        TimeRange(start: s(12), end: s(22))])
        // The sound has a silent gap where the still is, and stays in step with its picture.
        XCTAssertEqual(a.map(\.range), [TimeRange(start: .zero, end: s(3)), TimeRange(start: s(5), end: s(12)),
                                        TimeRange(start: s(12), end: s(22))])
        XCTAssertEqual(p.clip(later.id)!.start, s(12))
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(p.linkProblems(), [])
        // The still can be trimmed to any length, but not given a speed, ramp or reverse.
        try p.trimEnd(still.id, to: s(30), ripple: true)
        XCTAssertEqual(p.clip(still.id)!.duration, s(27))
        let same = try p.setSpeed(still.id, 3)
        XCTAssertEqual(same.duration, s(27))
        try p.setSpeedRamp(still.id, [SpeedKey(time: .zero, speed: 2)])
        try p.setReversed(still.id, true)
        XCTAssertEqual(p.clip(still.id)!.speedRamp, nil)
        XCTAssertFalse(p.clip(still.id)!.reversed)
        XCTAssertThrowsError(try p.detachAudio(still.id))
        XCTAssertEqual(p.problems(), [])
        // Nothing under the time: refused.
        XCTAssertThrowsError(try p.freezeFrame(at: s(200), duration: s(1)))
    }

    func testFreezeOfAReversedOrRampedClip() throws {
        let (p0, video, _, _, v1, _) = makeProject()
        var p = p0
        let clip = try p.insert(media: video, inTrack: v1, at: .zero, linkSound: false)
        try p.setReversed(clip.id, true)
        // At the very start of a reversed clip the frame shown is the media's last.
        let still = try p.freezeFrame(at: .zero, duration: s(1), in: clip.id)
        XCTAssertEqual(still.sourceStart, s(10) - FrameRate.fps30.frame)
        XCTAssertEqual(p.problems(), [])
        try p.setSpeedRamp(clip.id, [SpeedKey(time: .zero, speed: 0.5), SpeedKey(time: s(4), speed: 2)])
        let c = p.clip(clip.id)!
        let shown = c.sourceTime(at: c.start + s(2))
        let second = try p.freezeFrame(at: c.start + s(2), duration: s(1))
        XCTAssertEqual(second.sourceStart, shown - FrameRate.fps30.frame)
        XCTAssertEqual(p.problems(), [])
    }

    func testKeyframesStayInMediaTime() throws {
        let (p0, video, _, _, v1, _) = makeProject()
        var p = p0
        let clip = try p.insert(media: video, inTrack: v1, at: .zero, linkSound: false)
        try p.setKeyframe(.opacity, of: clip.id, at: s(2), value: 0.2)
        try p.setKeyframe(.opacity, of: clip.id, at: s(6), value: 1)
        let picture = clip.sourceTime(at: s(2))
        let ramped = try p.applySpeedRampPreset(.rampUp, to: clip.id)
        // The keyframe moved with its picture.
        let at = ramped.timelineTime(atSource: picture)
        XCTAssertEqual(ramped.opacity(at: at), 0.2, accuracy: 1e-6)
        XCTAssertTrue(p.hasKeyframe(ramped.keyframes.opacity, of: ramped, at: at))
        let reversed = try p.setReversed(clip.id, true)
        XCTAssertEqual(reversed.opacity(at: reversed.timelineTime(atSource: picture)), 0.2, accuracy: 1e-6)
    }

    func testOldProjectsAndSaving() throws {
        let (p0, video, _, _, v1, _) = makeProject()
        var p = p0
        let clip = try p.insert(media: video, inTrack: v1, at: .zero)
        try p.applySpeedRampPreset(.slowMoHit, to: clip.id, at: s(3))
        try p.setReversed(clip.id, true)
        try p.setSlowMotionQuality(clip.id, .opticalFlow)
        _ = try p.freezeFrame(at: s(1), duration: s(1))
        let back = try ProjectFile.decode(ProjectFile.encode(p))
        XCTAssertEqual(back, p)
        // A clip saved before time remapping opens plain.
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Clip(mediaID: video, start: .zero, duration: s(1)))) as! [String: Any]
        for key in ["speedRamp", "reversed", "freeze", "slowMotionQuality"] { json[key] = nil }
        let old = try JSONDecoder().decode(Clip.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.speedRamp)
        XCTAssertFalse(old.reversed || old.freeze)
        XCTAssertEqual(old.slowMotionQuality, .frameSampling)
        // Adjust can't change the timing.
        try p.adjust(clip.id) { $0.reversed = false; $0.speedRamp = nil; $0.freeze = true }
        XCTAssertEqual(p.clip(clip.id)!.reversed, true)
        XCTAssertNotNil(p.clip(clip.id)!.speedRamp)
        XCTAssertFalse(p.clip(clip.id)!.freeze)
    }

    func testLinkingNeedsTheSameTiming() throws {
        let (p0, video, _, _, v1, a1) = makeProject()
        var p = p0
        let picture = try p.insert(media: video, inTrack: v1, at: .zero, linkSound: false)
        let sound = try p.insert(media: video, inTrack: a1, at: .zero)
        try p.setReversed(picture.id, true)
        XCTAssertThrowsError(try p.link([picture.id, sound.id]))
        try p.setReversed(sound.id, true)
        XCTAssertNoThrow(try p.link([picture.id, sound.id]))
    }

    func testSlowMotionMix() {
        let frame = FrameRate.fps30.frame
        var clip = Clip(mediaID: UUID(), start: .zero, duration: s(4), speed: 0.25)
        XCTAssertNil(clip.slowMotionMix(at: s(1), mediaFrame: frame, mediaLength: s(10)))
        clip.slowMotionQuality = .frameBlending
        // At 0.25× each media frame lasts four timeline frames: a quarter of the way on each.
        XCTAssertEqual(clip.slowMotionMix(at: .zero, mediaFrame: frame, mediaLength: s(10))!, 0, accuracy: 1e-9)
        XCTAssertEqual(clip.slowMotionMix(at: frame, mediaFrame: frame, mediaLength: s(10))!, 0.25, accuracy: 1e-6)
        XCTAssertEqual(clip.slowMotionMix(at: frame.scaled(by: 3), mediaFrame: frame, mediaLength: s(10))!, 0.75, accuracy: 1e-6)
        clip.reversed = true
        XCTAssertEqual(clip.slowMotionMix(at: frame, mediaFrame: frame, mediaLength: s(10))!, 0.25, accuracy: 1e-6)
        // Not at 1× or faster.
        clip.speed = 2
        XCTAssertNil(clip.slowMotionMix(at: frame, mediaFrame: frame, mediaLength: s(10)))
    }

    func testPiecesForTheEngine() {
        let frame = FrameRate.fps30.frame
        var clip = Clip(mediaID: UUID(), start: s(2), duration: s(4), sourceStart: s(1))
        clip.speedRamp = [SpeedKey(time: s(1), speed: 0.5, easing: .easeInOut), SpeedKey(time: s(3), speed: 2)]
        let length = s(10)
        for reversed in [false, true] {
            clip.reversed = reversed
            let pieces = clip.remapPieces(before: s(0.5), after: s(1), mediaLength: length, step: frame.scaled(by: 2), holdFrame: frame)
            XCTAssertEqual(pieces.first?.timeline.start, s(1.5))
            XCTAssertEqual(pieces.last?.timeline.end, s(7))
            for (a, b) in zip(pieces, pieces.dropFirst()) {
                XCTAssertEqual(a.timeline.end, b.timeline.start)
                if !a.hold && !b.hold { XCTAssertEqual(a.source.end, b.source.start) }
            }
            XCTAssertTrue(pieces.allSatisfy { $0.reversedFile == reversed && $0.source.start >= .zero && $0.source.end <= length })
            // Short pieces only where the speed changes; the steady stretches are one piece each.
            XCTAssertGreaterThan(pieces.count, 20)
            XCTAssertLessThan(pieces.count, 40)
            // Each piece plays the media the clip shows there.
            for piece in pieces where !piece.hold {
                let t = piece.timeline.start
                let shown = clip.sourceTime(at: t)
                let file = reversed ? length - shown : shown
                XCTAssertLessThanOrEqual(abs((file - piece.source.start).flicks), 8)
            }
        }
        // Past the end of the media: the last frame is held.
        clip.reversed = false
        let tail = clip.remapPieces(after: s(10), mediaLength: length, step: frame, holdFrame: frame)
        XCTAssertTrue(tail.last!.hold)
        XCTAssertEqual(tail.last!.source, TimeRange(start: length - frame, end: length))
        // A freeze frame is one held frame.
        var still = Clip(mediaID: UUID(), start: s(1), duration: s(3), sourceStart: s(4))
        still.freeze = true
        XCTAssertEqual(still.remapPieces(mediaLength: length, step: frame, holdFrame: frame),
                       [RemapPiece(timeline: still.range, source: TimeRange(start: s(4), duration: frame), hold: true, reversedFile: false)])
        // A plain reversed clip is one piece of the reversed file.
        var back = Clip(mediaID: UUID(), start: .zero, duration: s(2), sourceStart: s(3), speed: 2)
        back.reversed = true
        XCTAssertEqual(back.remapPieces(mediaLength: length, step: frame, holdFrame: frame),
                       [RemapPiece(timeline: back.range, source: TimeRange(start: s(3), end: s(7)), hold: false, reversedFile: true)])
    }
}

private func XCTAssertEqual(_ a: Time, _ b: Time, accuracy: Int64, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertLessThanOrEqual(abs((a - b).flicks), accuracy, message, file: file, line: line)
}
