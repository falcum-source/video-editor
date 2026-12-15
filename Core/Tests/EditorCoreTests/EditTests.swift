import XCTest
@testable import EditorCore

func s(_ seconds: Double) -> Time { Time(seconds: seconds) }

/// A named easing or a custom curve, its handles sometimes out of range (the edits keep them in).
func randomEasing<R: RandomNumberGenerator>(_ dice: inout R) -> Easing {
    if Int.random(in: 0..<3, using: &dice) > 0 { return Easing.presets.randomElement(using: &dice)! }
    return .cubicBezier(x1: Double.random(in: -0.5...1.5, using: &dice), y1: Double.random(in: -3...3, using: &dice),
                        x2: Double.random(in: -0.5...1.5, using: &dice), y2: Double.random(in: -3...3, using: &dice))
}

func makeProject() -> (Project, video: UUID, audio: UUID, image: UUID, v1: UUID, a1: UUID) {
    var p = Project(name: "Test")
    let video = MediaItem(name: "clip", kind: .video, fileName: "clip.mov", duration: s(10), width: 1920, height: 1080,
                          frameRate: .fps30, hasAudio: true)
    let audio = MediaItem(name: "song", kind: .audio, fileName: "song.m4a", duration: s(60), hasAudio: true)
    let image = MediaItem(name: "photo", kind: .image, fileName: "photo.jpg", duration: .zero, width: 4000, height: 3000)
    p.media = [video, audio, image]
    return (p, video.id, audio.id, image.id, p.tracks[0].id, p.tracks[1].id)
}

final class TimeTests: XCTestCase {
    func testFramesAreExact() {
        for rate in [FrameRate.fps24, .fps25, .fps30, .fps50, .fps60, .ntsc24, .ntsc30, .ntsc60] {
            XCTAssertEqual(rate.frame.flicks * rate.numerator, Time.perSecond * rate.denominator)
        }
        XCTAssertEqual(FrameRate.fps30.time(ofFrame: 30), s(1))
        XCTAssertEqual(FrameRate.ntsc30.time(ofFrame: 30000), s(1001))
    }

    func testSnapAndTimecode() {
        let r = FrameRate.fps30
        XCTAssertEqual(r.snap(s(0.51)), r.time(ofFrame: 15))
        XCTAssertEqual(r.floor(s(0.99)), r.time(ofFrame: 29))
        XCTAssertEqual(r.ceil(s(0.01)), r.time(ofFrame: 1))
        XCTAssertEqual(r.timecode(s(3723.5)), "01:02:03:15")
    }

    func testCodableIsOneNumber() throws {
        let data = try JSONEncoder().encode([s(1)])
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "[705600000]")
        XCTAssertEqual(try JSONDecoder().decode([Time].self, from: data), [s(1)])
    }
}

final class EditTests: XCTestCase {
    func testAppendAndWrongTrack() throws {
        var (p, video, audio, image, v1, a1) = makeProject()
        try p.append(media: video, toTrack: v1)
        let still = try p.append(media: image, toTrack: v1)
        XCTAssertEqual(still.start, s(10))
        XCTAssertEqual(still.duration, Project.stillDuration)
        XCTAssertThrowsError(try p.append(media: audio, toTrack: v1)) { XCTAssertEqual($0 as? EditError, .wrongTrackKind) }
        // The video's sound is on A1 (0–10), linked to its picture: the song goes after it.
        try p.append(media: audio, toTrack: a1)
        XCTAssertEqual(p.duration, s(70))
        XCTAssertEqual(p.problems(), [])
    }

    func testSplit() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        let halves = try p.split(clip.id, at: s(4))
        let left = p.clip(halves.left)!, right = p.clip(halves.right)!
        XCTAssertEqual(left.id, clip.id)
        XCTAssertEqual(left.range, TimeRange(start: .zero, duration: s(4)))
        XCTAssertEqual(right.range, TimeRange(start: s(4), duration: s(6)))
        XCTAssertEqual(right.sourceStart, s(4))
        XCTAssertThrowsError(try p.split(clip.id, at: s(4)))
        XCTAssertThrowsError(try p.split(clip.id, at: .zero))
        XCTAssertEqual(p.problems(), [])
    }

    func testSplitKeepsSourceWithSpeed() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        XCTAssertEqual(try p.setSpeed(clip.id, 2).duration, s(5))
        let halves = try p.split(clip.id, at: s(2))
        XCTAssertEqual(p.clip(halves.right)!.sourceStart, s(4))
        XCTAssertEqual(p.clip(halves.right)!.sourceDuration, s(6))
    }

    func testTrimStopsAtMediaAndNeighbours() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let a = try p.append(media: video, toTrack: v1)
        let b = try p.append(media: video, toTrack: v1)
        // The second clip's left edge: in by 2 s, then out again as far as it goes (the first clip is in the way).
        XCTAssertEqual(try p.trimStart(b.id, to: s(12)).sourceStart, s(2))
        XCTAssertEqual(try p.trimStart(b.id, to: s(0)).start, s(10))
        // The first clip's right edge can't pass its media's end or the next clip.
        XCTAssertEqual(try p.trimEnd(a.id, to: s(6)).duration, s(6))
        XCTAssertEqual(try p.trimEnd(a.id, to: s(30)).end, s(10))
        // Never shorter than a frame.
        XCTAssertEqual(try p.trimEnd(a.id, to: s(-5)).duration, FrameRate.fps30.frame)
        XCTAssertEqual(try p.trimStart(b.id, to: s(99)).duration, FrameRate.fps30.frame)
        XCTAssertEqual(p.problems(), [])
    }

    func testTrimStartStopsAtMediaStart() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let a = try p.insert(media: video, inTrack: v1, at: s(20))
        try p.trimStart(a.id, to: s(23))
        let back = try p.trimStart(a.id, to: s(5))
        XCTAssertEqual(back.start, s(20))
        XCTAssertEqual(back.sourceStart, .zero)
        XCTAssertEqual(back.duration, s(10))
    }

    func testRippleTrimAndDelete() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let a = try p.append(media: video, toTrack: v1)
        let b = try p.append(media: video, toTrack: v1)
        let c = try p.append(media: video, toTrack: v1)
        try p.trimEnd(a.id, to: s(4), ripple: true)
        XCTAssertEqual(p.clip(b.id)!.start, s(4))
        XCTAssertEqual(p.clip(c.id)!.start, s(14))
        try p.remove(b.id, ripple: true)
        XCTAssertEqual(p.clip(c.id)!.start, s(4))
        try p.remove(a.id)
        XCTAssertEqual(p.clip(c.id)!.start, s(4))
        XCTAssertEqual(p.problems(), [])
    }

    func testMoveFindsNearestFreeSpace() throws {
        var (p, video, _, image, v1, _) = makeProject()
        let a = try p.append(media: video, toTrack: v1)            // 0–10
        let b = try p.insert(media: video, inTrack: v1, at: s(13)) // 13–23: a 3 s gap before it
        let still = try p.append(media: image, toTrack: v1)        // 23–28
        // Dropped on top of the first clip: the 5 s picture doesn't fit the 3 s gap, so it goes after the last clip
        // or before... the nearest free start is the end again.
        XCTAssertEqual(try p.move(still.id, toTrack: v1, start: s(2)).start, s(23))
        try p.trimEnd(still.id, to: s(25))                         // now 2 s long: it fits the gap
        XCTAssertEqual(try p.move(still.id, toTrack: v1, start: s(9)).start, s(10))
        XCTAssertEqual(try p.move(still.id, toTrack: v1, start: s(12.5)).start, s(11))
        let v2 = p.addTrack(.video)
        XCTAssertEqual(try p.move(still.id, toTrack: v2, start: s(3)).start, s(3))
        XCTAssertEqual(p.tracks.map(\.name), ["V1", "V2", "A1"])
        XCTAssertNotNil(p.clip(a.id)); XCTAssertNotNil(p.clip(b.id))
        XCTAssertEqual(p.problems(), [])
    }

    func testInsertRippleAndOverwrite() throws {
        var (p, video, _, image, v1, _) = makeProject()
        let a = try p.append(media: video, toTrack: v1)
        let still = try p.insert(media: image, inTrack: v1, at: s(4), mode: .ripple)
        XCTAssertEqual(p.tracks[0].clips.map(\.start), [.zero, s(4), s(9)])
        XCTAssertEqual(p.tracks[0].clips[2].sourceStart, s(4))
        XCTAssertEqual(p.clip(a.id)!.duration, s(4))
        XCTAssertEqual(p.problems(), [])

        // Overwrite across the picture's end and into the last piece.
        try p.insert(media: image, inTrack: v1, at: s(8), mode: .overwrite)
        XCTAssertEqual(p.tracks[0].clips.map(\.start), [.zero, s(4), s(8), s(13)])
        XCTAssertEqual(p.clip(still.id)!.duration, s(4))
        XCTAssertEqual(p.tracks[0].clips[3].sourceStart, s(8))
        XCTAssertEqual(p.problems(), [])

        // Overwrite in the middle of one clip cuts it in two.
        var (q, video2, _, image2, w1, _) = makeProject()
        try q.append(media: video2, toTrack: w1)
        try q.insert(media: image2, inTrack: w1, at: s(2), mode: .overwrite)
        XCTAssertEqual(q.tracks[0].clips.map(\.range.end), [s(2), s(7), s(10)])
        XCTAssertEqual(q.problems(), [])
    }

    func testSpeedMakesRoom() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let a = try p.append(media: video, toTrack: v1)
        let b = try p.append(media: video, toTrack: v1)
        XCTAssertEqual(try p.setSpeed(a.id, 0.5).duration, s(20))
        XCTAssertEqual(p.clip(b.id)!.start, s(20))
        XCTAssertEqual(try p.setSpeed(a.id, 1000).speed, 20)
        XCTAssertEqual(p.problems(), [])
    }

    func testAdjustCannotMoveTheClip() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let a = try p.append(media: video, toTrack: v1)
        try p.adjust(a.id) { $0.volume = 9; $0.opacity = -1; $0.start = s(50); $0.transform.x = 0.25 }
        let now = p.clip(a.id)!
        XCTAssertEqual(now.volume, 4); XCTAssertEqual(now.opacity, 0)
        XCTAssertEqual(now.start, .zero); XCTAssertEqual(now.transform.x, 0.25)
    }

    func testTrimsComeBackToTheFullLengthAtAnySpeed() throws {
        // Dragging an edge in and all the way out again must reach the media's first and last frame exactly,
        // whatever the speed and frame rate: rounding must never cost a frame.
        for rate in [FrameRate.fps24, .fps25, .fps30, .ntsc30, .fps60, .ntsc60] {
            for speed in [0.05, 0.25, 0.5, 1, 1.37, 2, 3, 7.3, 20] {
                var (p, video, _, _, v1, _) = makeProject()
                p.settings.frameRate = rate
                let clip = try p.insert(media: video, inTrack: v1, at: s(100))
                let full = try p.setSpeed(clip.id, speed)
                let name = "\(rate.framesPerSecond) fps at \(speed)x"
                // The most frames the 10 s of media can fill at this speed: one more would run past its end.
                let longest = try p.trimEnd(clip.id, to: s(9999))
                XCTAssertGreaterThanOrEqual(longest.duration, full.duration, name)
                XCTAssertLessThanOrEqual(longest.sourceDuration, s(10) + Time(flicks: 128), name)
                XCTAssertGreaterThan((longest.duration + rate.frame).scaled(by: speed), s(10) + Time(flicks: 128), name)
                // In and all the way out again: the same frame, every time.
                try p.trimEnd(clip.id, to: full.start + rate.frame)
                XCTAssertEqual(try p.trimEnd(clip.id, to: s(9999)).duration, longest.duration, name)
                try p.trimStart(clip.id, to: longest.end - rate.frame)
                let back = try p.trimStart(clip.id, to: .zero)
                XCTAssertEqual(back.start, full.start, name)
                XCTAssertEqual(back.duration, longest.duration, name)
                XCTAssertLessThanOrEqual(back.sourceStart.flicks, 64, name)
                XCTAssertEqual(p.problems(), [], name)
            }
        }
    }

    func testDuplicate() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let a = try p.append(media: video, toTrack: v1)
        let b = try p.append(media: video, toTrack: v1)
        try p.trimEnd(a.id, to: s(4), ripple: true)
        let copy = try p.duplicate(a.id)
        XCTAssertNotEqual(copy.id, a.id)
        XCTAssertEqual(copy.range, TimeRange(start: s(4), duration: s(4)))
        XCTAssertEqual(p.clip(b.id)!.start, s(8))
        XCTAssertEqual(p.problems(), [])
    }

    func testDetachAudio() throws {
        var (p, video, audio, image, v1, a1) = makeProject()
        let clip = try p.insert(media: video, inTrack: v1, at: s(2))
        try p.trimStart(clip.id, to: s(3))
        let sound = try p.detachAudio(clip.id)
        XCTAssertEqual(p.locate(sound.id)!.track, 1)
        XCTAssertEqual(sound.range, p.clip(clip.id)!.range)
        XCTAssertEqual(sound.sourceStart, s(1))
        XCTAssertTrue(p.clip(clip.id)!.muted)
        XCTAssertFalse(sound.muted)
        // Its sound is already apart: not a second time.
        XCTAssertThrowsError(try p.detachAudio(clip.id)) { XCTAssertEqual($0 as? EditError, .noSound) }
        // A picture has no sound; a sound clip isn't on a video track.
        let still = try p.append(media: image, toTrack: v1)
        XCTAssertThrowsError(try p.detachAudio(still.id)) { XCTAssertEqual($0 as? EditError, .noSound) }
        XCTAssertThrowsError(try p.detachAudio(sound.id)) { XCTAssertEqual($0 as? EditError, .wrongTrackKind) }
        // The audio track is taken there: a second video's sound gets a new track.
        try p.insert(media: audio, inTrack: a1, at: s(40))
        let other = try p.insert(media: video, inTrack: v1, at: s(45))
        let second = try p.detachAudio(other.id)
        XCTAssertEqual(p.tracks.map(\.name), ["V1", "A1", "A2"])
        XCTAssertEqual(p.locate(second.id)!.track, 2)
        // The detached sound can be cut and moved like any clip, and a video with sound can be put on an audio
        // track directly.
        try p.split(second.id, at: s(48))
        try p.insert(media: video, inTrack: a1, at: s(120))
        XCTAssertThrowsError(try p.insert(media: image, inTrack: a1, at: s(200))) {
            XCTAssertEqual($0 as? EditError, .wrongTrackKind)
        }
        XCTAssertEqual(p.problems(), [])
    }

    func testMoveTrack() throws {
        var (p, _, _, _, v1, a1) = makeProject()
        let v2 = p.addTrack(.video), v3 = p.addTrack(.video), a2 = p.addTrack(.audio)
        XCTAssertEqual(p.tracks.map(\.id), [v1, v2, v3, a1, a2])
        try p.moveTrack(v1, by: 2)
        XCTAssertEqual(p.tracks.map(\.id), [v2, v3, v1, a1, a2])
        try p.moveTrack(v1, by: 5)       // already on top: stays
        try p.moveTrack(v3, by: -9)      // to the bottom
        XCTAssertEqual(p.tracks.map(\.id), [v3, v2, v1, a1, a2])
        try p.moveTrack(a2, by: -1)
        XCTAssertEqual(p.tracks.map(\.id), [v3, v2, v1, a2, a1])
        XCTAssertEqual(p.problems(), [])
    }

    func testLockedTrack() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let a = try p.append(media: video, toTrack: v1)
        p.tracks[0].locked = true
        XCTAssertThrowsError(try p.remove(a.id)) { XCTAssertEqual($0 as? EditError, .trackLocked) }
        XCTAssertThrowsError(try p.split(a.id, at: s(1)))
        XCTAssertThrowsError(try p.removeTrack(v1)) { XCTAssertEqual($0 as? EditError, .lastTrack) }
    }

    func testSnap() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let a = try p.append(media: video, toTrack: v1)
        let points = p.snapPoints(extra: [s(3)])
        XCTAssertEqual(points, [.zero, s(3), s(10)])
        XCTAssertEqual(Project.snap(s(9.8), to: points, tolerance: s(0.25)), s(10))
        XCTAssertEqual(Project.snap(s(3.1), to: points, tolerance: s(0.25)), s(3))
        XCTAssertNil(Project.snap(s(6), to: points, tolerance: s(0.25)))
        XCTAssertEqual(p.snapPoints(ignoring: a.id), [.zero])
    }

    func testNtscProjectStaysOnGrid() throws {
        var (p, video, _, _, v1, _) = makeProject()
        p.settings.frameRate = .ntsc30
        let a = try p.append(media: video, toTrack: v1)
        let halves = try p.split(a.id, at: s(3.3333))
        try p.trimEnd(halves.right, to: s(7.7777))
        try p.setSpeed(halves.left, 1.37)
        XCTAssertEqual(p.problems(), [])
    }
}

final class HistoryTests: XCTestCase {
    func testUndoRedo() throws {
        let (p, video, _, _, v1, _) = makeProject()
        var h = History(p)
        let clip = try h.perform("Add") { try $0.append(media: video, toTrack: v1) }
        try h.perform("Split") { _ = try $0.split(clip.id, at: s(5)) }
        XCTAssertEqual(h.project.tracks[0].clips.count, 2)
        XCTAssertEqual(h.undoName, "Split")
        XCTAssertTrue(h.undo())
        XCTAssertEqual(h.project.tracks[0].clips.count, 1)
        XCTAssertEqual(h.redoName, "Split")
        XCTAssertTrue(h.redo())
        XCTAssertEqual(h.project.tracks[0].clips.count, 2)
        h.undo(); h.undo()
        XCTAssertEqual(h.project, p)
        XCTAssertFalse(h.undo())
    }

    func testFailedEditChangesNothing() {
        let (p, _, _, _, _, _) = makeProject()
        var h = History(p)
        XCTAssertThrowsError(try h.perform("Remove") { try $0.remove(UUID()) })
        XCTAssertFalse(h.canUndo)
        // An edit that changes nothing is no undo step either.
        h.perform("Nothing") { _ in }
        XCTAssertFalse(h.canUndo)
    }

    func testDragIsOneStep() throws {
        let (p, video, _, _, v1, _) = makeProject()
        var h = History(p)
        let clip = try h.perform("Add") { try $0.append(media: video, toTrack: v1) }
        h.beginDrag()
        for t in stride(from: 1.0, through: 4.0, by: 0.5) {
            try h.perform("Move") { _ = try $0.move(clip.id, toTrack: v1, start: s(t)) }
        }
        h.endDrag("Move")
        XCTAssertEqual(h.undoSteps.count, 2)
        h.undo()
        XCTAssertEqual(h.project.clip(clip.id)!.start, .zero)
        h.redo()
        XCTAssertEqual(h.project.clip(clip.id)!.start, s(4))
        h.beginDrag()
        try h.perform("Move") { _ = try $0.move(clip.id, toTrack: v1, start: s(8)) }
        h.cancelDrag()
        XCTAssertEqual(h.project.clip(clip.id)!.start, s(4))
        XCTAssertEqual(h.undoSteps.count, 2)
    }
}

final class FileAndPlanTests: XCTestCase {
    func testSaveAndLoad() throws {
        var (p, video, _, _, v1, _) = makeProject()
        try p.append(media: video, toTrack: v1)
        let data = try ProjectFile.encode(p)
        XCTAssertEqual(try ProjectFile.decode(data), p)
        var newer = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        newer["format"] = 99
        let newerData = try JSONSerialization.data(withJSONObject: newer)
        XCTAssertThrowsError(try ProjectFile.decode(newerData)) {
            XCTAssertEqual($0 as? ProjectFile.Failure, .newerFormat(99))
        }
    }

    func testRenderSegments() throws {
        var (p, video, audio, image, v1, a1) = makeProject()
        let v2 = p.addTrack(.video)
        let base = try p.insert(media: video, inTrack: v1, at: s(2))       // V1 2–12
        let over = try p.insert(media: image, inTrack: v2, at: s(10))      // V2 10–15
        try p.insert(media: image, inTrack: v2, at: s(20))                 // V2 20–25
        try p.append(media: audio, toTrack: a1)                            // A1 12–72, after the video's sound
        let plan = RenderPlan.videoSegments(p)
        XCTAssertEqual(plan.map(\.range.start), [.zero, s(2), s(10), s(12), s(15), s(20), s(25)])
        XCTAssertEqual(plan.last!.range.end, s(72))
        XCTAssertEqual(plan.map { $0.layers.map(\.trackIndex) }, [[], [0], [0, 1], [1], [], [1], []])
        XCTAssertEqual(plan[2].layers.map(\.clip.id), [base.id, over.id])
        // No holes.
        for (a, b) in zip(plan, plan.dropFirst()) { XCTAssertEqual(a.range.end, b.range.start) }
        p.tracks[1].hidden = true
        XCTAssertEqual(RenderPlan.videoSegments(p).map { $0.layers.count }, [0, 1, 0])
        XCTAssertEqual(RenderPlan.videoSegments(Project(name: "Empty")).count, 0)
    }
}

/// Thousands of random edits: whatever is done, the project must stay sound (no overlaps, on the frame grid, inside
/// the media) and undo must bring back exactly what was there.
final class RandomEditTests: XCTestCase {
    /// A named easing, or a custom curve whose handles may be far out of bounds or not numbers at all.
    func randomEasing(_ dice: inout Dice) -> Easing {
        if Bool.random(using: &dice) { return Easing.allCases.randomElement(using: &dice)! }
        func handle() -> Double {
            Int.random(in: 0..<8, using: &dice) == 0 ? .nan : Double.random(in: -3...3, using: &dice)
        }
        return .cubicBezier(x1: handle(), y1: handle(), x2: handle(), y2: handle())
    }

    struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            var x = state
            x ^= x >> 33; x = x &* 0xff51afd7ed558ccd; x ^= x >> 33
            return x
        }
    }

    func testRandomEditsKeepTheProjectSound() throws {
        for seed in 1...40 {
            var dice = Dice(state: UInt64(seed))
            var (p, video, audio, image, _, _) = makeProject()
            p.settings.frameRate = [.fps30, .ntsc30, .fps24, .fps60][seed % 4]
            var h = History(p)
            let media = [video, audio, image]
            for step in 0..<300 {
                let before = h.project
                let clips = before.tracks.flatMap(\.clips)
                let clip = clips.randomElement(using: &dice)
                let time = Time(seconds: Double.random(in: -2...80, using: &dice))
                let name = "seed \(seed) step \(step)"
                // Every edit is also done straight on a copy of the project: one that fails must change nothing
                // there either (the edits work on a copy of their own).
                let roll = dice
                func edit(_ p: inout Project) throws {
                    switch Int.random(in: 0..<96, using: &dice) {
                    case 0, 1, 27:
                        let item = media.randomElement(using: &dice)!
                        // Any track: a video on an audio track is its sound alone, a picture there is refused.
                        let track = p.tracks.randomElement(using: &dice)!
                        let mode = [PlaceMode.nearestFree, .ripple, .overwrite].randomElement(using: &dice)!
                        try p.insert(media: item, inTrack: track.id, at: time, mode: mode,
                                     linkSound: Int.random(in: 0..<4, using: &dice) > 0)
                    case 28:
                        // Link it with a clip at the same place on another track, or with any clip (mostly refused).
                        if let clip {
                            let same = clips.filter { $0.id != clip.id && $0.range == clip.range }
                            if let other = same.randomElement(using: &dice) ?? clips.randomElement(using: &dice) {
                                try p.link([clip.id, other.id])
                            }
                        }
                    case 29: if let clip { try p.unlink(clip.id) }
                    case 30:
                        // Speed ramps: random keys (some outside the clip, some out of range), or cleared.
                        if let clip {
                            if Int.random(in: 0..<5, using: &dice) == 0 {
                                try p.clearSpeedRamp(clip.id)
                            } else {
                                let keys = (0..<Int.random(in: 0...4, using: &dice)).map { _ in
                                    SpeedKey(time: Time(seconds: Double.random(in: -2...12, using: &dice)),
                                             speed: Double.random(in: 0.01...30, using: &dice),
                                             easing: randomEasing(&dice))
                                }
                                try p.setSpeedRamp(clip.id, keys)
                            }
                        }
                    case 31:
                        if let clip {
                            try p.applySpeedRampPreset(SpeedRampPreset.allCases.randomElement(using: &dice)!, to: clip.id,
                                                       at: Bool.random(using: &dice) ? time : nil)
                        }
                    case 32:
                        if let clip {
                            if Bool.random(using: &dice) {
                                try p.setReversed(clip.id, Bool.random(using: &dice))
                            } else {
                                try p.setSlowMotionQuality(clip.id, SlowMotionQuality.allCases.randomElement(using: &dice)!)
                            }
                        }
                    case 33:
                        try p.freezeFrame(at: time, duration: Time(seconds: Double.random(in: -1...6, using: &dice)),
                                          in: Bool.random(using: &dice) ? clip?.id : nil)
                    case 2: if let clip { _ = try p.split(clip.id, at: time) }
                    case 3: if let clip { try p.trimStart(clip.id, to: time) }
                    case 4: if let clip { try p.trimEnd(clip.id, to: time, ripple: Bool.random(using: &dice)) }
                    case 5: if let clip { try p.remove(clip.id, ripple: Bool.random(using: &dice)) }
                    case 6:
                        if let clip {
                            let track = p.tracks.randomElement(using: &dice)!
                            let mode = [PlaceMode.nearestFree, .ripple, .overwrite].randomElement(using: &dice)!
                            try p.move(clip.id, toTrack: track.id, start: time, mode: mode)
                        }
                    case 7: if let clip { try p.setSpeed(clip.id, Double.random(in: 0.01...30, using: &dice)) }
                    case 8: p.splitAll(at: time)
                    case 9: if p.tracks.count < 8 { p.addTrack(Bool.random(using: &dice) ? .video : .audio) }
                    case 10: if let clip { try p.duplicate(clip.id) }
                    case 11: if let clip, p.tracks.count < 10 { try p.detachAudio(clip.id) }
                    case 14:
                        if let clip {
                            try p.adjust(clip.id) {
                                $0.fadeIn = Time(seconds: Double.random(in: -1...12, using: &dice))
                                $0.fadeOut = Time(seconds: Double.random(in: -1...12, using: &dice))
                                $0.color.exposure = Double.random(in: -5...5, using: &dice)
                                $0.transitionIn = Transition()  // ignored: transitions go through setTransition
                            }
                        }
                    case 15:
                        if let clip {
                            let t = Bool.random(using: &dice) ? nil
                                : Transition(kind: TransitionKind.allCases.randomElement(using: &dice)!,
                                             duration: Time(seconds: Double.random(in: 0...20, using: &dice)))
                            try p.setTransition(clip.id, t)
                        }
                    case 16:
                        let track = p.tracks.randomElement(using: &dice)!
                        try p.insertTitle(TitleContent(text: "Hi", size: 5), inTrack: track.id, at: time,
                                          duration: Time(seconds: Double.random(in: 0...8, using: &dice)))
                    case 17:
                        if let m = p.markers.randomElement(using: &dice), Bool.random(using: &dice) {
                            p.updateMarker(m.id) { $0.time = time }
                        } else {
                            p.addMarker(at: time)
                        }
                    case 18: if let clip { try p.addEffect(EffectKind.allCases.randomElement(using: &dice)!, to: clip.id) }
                    case 19:
                        if let clip, let effect = clip.effects.randomElement(using: &dice),
                           let key = effect.kind.parameters.randomElement(using: &dice)?.key {
                            let value = Double.random(in: -500...500, using: &dice)
                            switch Int.random(in: 0..<5, using: &dice) {
                            case 0: try p.setEffectParameter(key, of: effect.id, in: clip.id, to: value, at: nil)
                            case 1: try p.setEffectParameter(key, of: effect.id, in: clip.id, to: value, at: time)
                            case 2: try p.setKeyframing(Bool.random(using: &dice), parameter: key, of: effect.id, in: clip.id, at: time)
                            case 3: try p.setEffectKeyframeEasing(randomEasing(&dice), parameter: key, of: effect.id, in: clip.id, at: time)
                            default: try p.moveEffect(effect.id, in: clip.id, to: Int.random(in: -1...3, using: &dice))
                            }
                        }
                    case 20:
                        if let clip {
                            let property = ClipProperty.allCases.randomElement(using: &dice)!
                            try p.setKeyframe(property, of: clip.id, at: time, value: Double.random(in: -200...200, using: &dice),
                                              easing: randomEasing(&dice))
                        }
                    case 21:
                        if let clip {
                            let property = ClipProperty.allCases.randomElement(using: &dice)!
                            if let k = clip.keyframes[property].randomElement(using: &dice), Bool.random(using: &dice) {
                                // Back to the timeline time of that keyframe.
                                try p.removeKeyframe(property, of: clip.id, at: clip.timelineTime(atSource: k.time))
                            } else if let k = clip.keyframes[property].randomElement(using: &dice), Bool.random(using: &dice) {
                                try p.setKeyframeEasing(randomEasing(&dice), property, of: clip.id,
                                                        at: clip.timelineTime(atSource: k.time))
                            } else {
                                try p.clearKeyframes(property, of: clip.id)
                            }
                        }
                    case 22:
                        if let clip {
                            if Bool.random(using: &dice) {
                                try p.setBlendMode(BlendMode.allCases.randomElement(using: &dice)!, of: clip.id)
                            } else if let mask = clip.masks.randomElement(using: &dice), Bool.random(using: &dice) {
                                try p.removeMask(mask.id, from: clip.id)
                            } else {
                                try p.addMask(MaskShape.allCases.randomElement(using: &dice)!, to: clip.id)
                            }
                        }
                    case 23:
                        if let clip, let mask = clip.masks.randomElement(using: &dice) {
                            let parameter = MaskParameter.allCases.randomElement(using: &dice)!
                            let value = Double.random(in: -600...600, using: &dice)
                            switch Int.random(in: 0..<4, using: &dice) {
                            case 0: try p.setMaskParameter(parameter, of: mask.id, in: clip.id, to: value, at: time)
                            case 1: try p.setMaskKeyframe(parameter, of: mask.id, in: clip.id, at: time, value: value,
                                                          easing: randomEasing(&dice))
                            case 2: try p.clearMaskKeyframes(parameter, of: mask.id, in: clip.id)
                            default:
                                try p.updateMask(mask.id, in: clip.id) {
                                    $0.inverted.toggle()
                                    $0[parameter].value = value
                                    $0[parameter].keyframes = [Keyframe(time: time, value: .nan)]   // ignored
                                }
                            }
                        }
                    case 24:
                        if let clip, let mask = clip.masks.randomElement(using: &dice) {
                            let parameter = MaskParameter.allCases.randomElement(using: &dice)!
                            if let k = mask[parameter].keyframes.randomElement(using: &dice) {
                                let at = clip.timelineTime(atSource: k.time)
                                if Bool.random(using: &dice) {
                                    try p.removeMaskKeyframe(parameter, of: mask.id, in: clip.id, at: at)
                                } else {
                                    try p.setMaskKeyframeEasing(randomEasing(&dice), parameter, of: mask.id, in: clip.id, at: at)
                                }
                            }
                        }
                    case 25: if let clip { try p.addAudioEffect(AudioEffectKind.allCases.randomElement(using: &dice)!, to: clip.id) }
                    case 26:
                        if let clip, let effect = clip.audioEffects.randomElement(using: &dice),
                           let key = effect.kind.parameters.randomElement(using: &dice)?.key {
                            let value = Double.random(in: -30000...30000, using: &dice)
                            switch Int.random(in: 0..<6, using: &dice) {
                            case 0: try p.setAudioEffectParameter(key, of: effect.id, in: clip.id, to: value, at: nil)
                            case 1: try p.setAudioEffectParameter(key, of: effect.id, in: clip.id, to: value, at: time)
                            case 2: try p.setAudioEffectKeyframing(Bool.random(using: &dice), parameter: key, of: effect.id, in: clip.id, at: time)
                            case 3: try p.setAudioEffectEnabled(effect.id, in: clip.id, Bool.random(using: &dice))
                            case 4: try p.removeAudioEffect(effect.id, from: clip.id)
                            default: try p.moveAudioEffect(effect.id, in: clip.id, to: Int.random(in: -1...3, using: &dice))
                            }
                        }
                    case 34...37: try ProEdits.random(&p, clip: clip, time: time, dice: &dice)   // TrimToolTests.swift
                    case 38:
                        // A look whose intensity is keyframed, and its keyframes' easing.
                        if let clip {
                            if clip.color.lut == nil || Int.random(in: 0..<4, using: &dice) == 0 {
                                try p.setLUT(Bool.random(using: &dice) ? .builtIn(BuiltInLook.allCases.randomElement(using: &dice)!) : nil,
                                             of: clip.id)
                            } else if let k = clip.color.lut?.intensityKeyframes.randomElement(using: &dice), Bool.random(using: &dice) {
                                try p.setLUTIntensityKeyframeEasing(randomEasing(&dice), of: clip.id,
                                                                    at: clip.timelineTime(atSource: k.time))
                            } else if Bool.random(using: &dice) {
                                try p.setLUTIntensityKeyframing(Bool.random(using: &dice), of: clip.id, at: time)
                            } else {
                                try p.setLUTIntensity(Double.random(in: -1...2, using: &dice), of: clip.id, at: time)
                            }
                        }
                    case 39...44: try NestEdits.random(&p, clip: clip, time: time, media: media, dice: &dice)   // NestingTests.swift
                    case 45:
                        // The mixer: faders, pan, master (sometimes not a number), mute and solo.
                        let track = p.tracks.randomElement(using: &dice)!
                        let v = Int.random(in: 0..<8, using: &dice) == 0 ? .nan : Double.random(in: -1...6, using: &dice)
                        switch Int.random(in: 0..<5, using: &dice) {
                        case 0: try p.setTrackVolume(track.id, to: v)
                        case 1: try p.setTrackPan(track.id, to: v)
                        case 2: try p.setMasterVolume(v)
                        case 3: try p.setTrackMuted(track.id, Bool.random(using: &dice))
                        default: try p.setTrackSolo(track.id, Bool.random(using: &dice), exclusive: Bool.random(using: &dice))
                        }
                    case 46:
                        // Normalising a clip's loudness.
                        if let clip { try p.changeClipGain(clip.id, by: Double.random(in: -30...30, using: &dice)) }
                    case 47:
                        // Noise reduction with a learned profile.
                        if let clip {
                            if let effect = clip.audioEffects.first(where: { $0.kind == .denoise }) {
                                let profile = NoiseProfile(sampleRate: 48_000, frameSize: 8,
                                                           power: (0..<5).map { _ in Float.random(in: 0...1, using: &dice) })
                                try p.setNoiseProfile(Bool.random(using: &dice) ? profile : nil, of: effect.id, in: clip.id)
                            } else {
                                try p.addAudioEffect([.denoise, .deEss, .deHum].randomElement(using: &dice)!, to: clip.id)
                            }
                        }
                    case 48...51: try TextEdits.random(&p, clip: clip, time: time, media: media, dice: &dice)   // TranscriptTests.swift
                    case let k where (56...59).contains(k):   // AudioAnalysisTests.swift
                        try AudioAnalysisEdits.random(&p, kind: k, clip: clip, time: time, dice: &dice)
                    case let k where (92...95).contains(k):   // AudioStreamTests.swift
                        try StreamEdits.random(&p, kind: k, clip: clip, time: time, dice: &dice)
                    case 68...71: try BinEdits.random(&p, clip: clip, time: time, media: media, dice: &dice)   // BinTests.swift
                    case let k where (76...79).contains(k):   // CaptionRulesTests.swift
                        try CaptionEdits.random(&p, kind: k, clip: clip, time: time, dice: &dice)
                    case let k where (72...75).contains(k):   // KeyframeGraphTests.swift
                        try KeyframeGraphEdits.random(&p, case: k, clip: clip, time: time, dice: &dice)
                    // Replace with clip, layouts and scene cuts (SceneToolTests.swift).
                    case 60: try SceneEdits.random(&p, case: 60, clip: clip, time: time, media: media, dice: &dice)
                    case 61: try SceneEdits.random(&p, case: 61, clip: clip, time: time, media: media, dice: &dice)
                    case 62: try SceneEdits.random(&p, case: 62, clip: clip, time: time, media: media, dice: &dice)
                    case 63: try SceneEdits.random(&p, case: 63, clip: clip, time: time, media: media, dice: &dice)
                    case 52...55: try ClipboardEdits.random(&p, clip: clip, time: time, dice: &dice)   // ClipboardTests.swift
                    case 84...87: try MixRoutingEdits.random(&p, time: time, dice: &dice)   // MixRoutingTests.swift
                    case 12: try p.moveTrack(p.tracks.randomElement(using: &dice)!.id, by: Int.random(in: -3...3, using: &dice))
                    default: try p.removeTrack(p.tracks.randomElement(using: &dice)!.id)
                    }
                }
                var direct = before
                do {
                    try edit(&direct)
                } catch {
                    XCTAssertEqual(direct, before, "\(name): a failed edit changed the project")
                }
                dice = roll
                do {
                    try h.perform(name) { try edit(&$0) }
                } catch is EditError {
                    XCTAssertEqual(h.project, before, name)
                    continue
                } catch is Project.LookError {
                    XCTAssertEqual(h.project, before, name)
                    continue
                } catch is NestError {
                    XCTAssertEqual(h.project, before, name)
                    continue
                } catch is GraphicError {
                    XCTAssertEqual(h.project, before, name)
                    continue
                } catch is BinError {
                    XCTAssertEqual(h.project, before, name)
                    continue
                }
                let problems = h.project.problems()
                XCTAssertEqual(problems, [], name)
                // Linked clips stay together, and a picture's sound plays once.
                XCTAssertEqual(h.project.linkProblems(), [], name)
                for track in h.project.tracks where track.kind == .video {
                    for clip in track.clips where h.project.linkedSound(of: clip) != nil {
                        XCTAssertFalse(h.project.playsOwnSound(clip), name)
                        XCTAssertEqual(h.project.linkedClips(of: clip.id).map(\.range), Array(repeating: clip.range, count: h.project.linkedClips(of: clip.id).count), name)
                    }
                }
                if !problems.isEmpty { return }
                // The render plan covers the whole timeline without holes.
                let plan = RenderPlan.videoSegments(h.project)
                XCTAssertEqual(plan.first?.range.start ?? .zero, .zero, name)
                XCTAssertEqual(plan.last?.range.end ?? .zero, h.project.duration, name)
                for (a, b) in zip(plan, plan.dropFirst()) { XCTAssertEqual(a.range.end, b.range.start, name) }
                XCTAssertFalse(plan.contains { $0.range.duration <= .zero }, name)
                for t in h.project.tracks.indices {
                    let played = h.project.playedTransitions(trackIndex: t)
                    for (a, b) in zip(played, played.dropFirst()) { XCTAssertLessThanOrEqual(a.window.end, b.window.start, name) }
                    for p in played {
                        XCTAssertGreaterThanOrEqual(p.window.start, p.outgoing.start, name)
                        XCTAssertLessThanOrEqual(p.window.end, p.incoming.end, name)
                    }
                }
                if h.project != before {
                    let after = h.project
                    XCTAssertTrue(h.undo(), name)
                    XCTAssertEqual(h.project, before, name)
                    XCTAssertTrue(h.redo(), name)
                    XCTAssertEqual(h.project, after, name)
                }
            }
        }
    }
}
