import XCTest
@testable import EditorCore

private let gap = FrameRate.fps30.frame
private func frameTime(_ i: Int, from start: Time = .zero) -> Time { start + Time(flicks: gap.flicks * Int64(i)) }

final class TrackingTests: XCTestCase {
    func testBoxes() {
        // Vision's lower-left rectangles and the editor's centred boxes are the same box.
        let box = PictureBox(lowerLeftX: 0.1, y: 0.6, width: 0.2, height: 0.3)
        XCTAssertEqual(box.centerX, -0.3, accuracy: 1e-12)
        XCTAssertEqual(box.centerY, -0.25, accuracy: 1e-12)   // high up in the picture: negative (y down)
        let back = box.lowerLeft
        XCTAssertEqual(back.x, 0.1, accuracy: 1e-12)
        XCTAssertEqual(back.y, 0.6, accuracy: 1e-12)
        XCTAssertEqual(box.overlap(box), 1, accuracy: 1e-12)
        XCTAssertEqual(box.overlap(PictureBox(centerX: 0.4, centerY: 0.3, width: 0.1, height: 0.1)), 0)
        let half = PictureBox(centerX: box.centerX + 0.1, centerY: box.centerY, width: 0.2, height: 0.3)
        XCTAssertEqual(box.overlap(half), 1.0 / 3, accuracy: 1e-9)
    }

    func testPathsInterpolateMergeAndSmooth() {
        let a = TrackedPath([TrackSample(time: frameTime(2), box: PictureBox(centerX: 0.2, centerY: 0, width: 0.1, height: 0.1)),
                             TrackSample(time: frameTime(0), box: PictureBox(centerX: 0, centerY: 0, width: 0.1, height: 0.1)),
                             TrackSample(time: frameTime(1), box: PictureBox(centerX: .nan, centerY: 0, width: 0.1, height: 0.1))])
        XCTAssertEqual(a.samples.map(\.time), [frameTime(0), frameTime(2)], "sorted, not-a-number dropped")
        XCTAssertEqual(a.box(at: frameTime(1))!.centerX, 0.1, accuracy: 1e-9)
        XCTAssertEqual(a.box(at: frameTime(9))!.centerX, 0.2)
        XCTAssertNil(TrackedPath([]).box(at: .zero))
        let backward = TrackedPath([TrackSample(time: frameTime(-1), box: PictureBox(centerX: -0.1, centerY: 0, width: 0.1, height: 0.1)),
                                    TrackSample(time: frameTime(0), box: PictureBox(centerX: 0.5, centerY: 0, width: 0.1, height: 0.1))])
        let both = backward.merged(with: a)
        XCTAssertEqual(both.samples.count, 3)
        XCTAssertEqual(both.box(at: frameTime(0))!.centerX, 0, "the later path wins where both have a time")
        XCTAssertEqual(both.span, frameTime(-1)...frameTime(2))

        // Jitter around a steady move mostly goes.
        let jittery = TrackedPath((0..<60).map { i in
            TrackSample(time: frameTime(i), box: PictureBox(centerX: 0.005 * Double(i) + (i % 2 == 0 ? 0.01 : -0.01),
                                                            centerY: 0, width: 0.1, height: 0.1))
        })
        let calm = jittery.smoothed(seconds: 0.2)
        for i in 15..<45 { XCTAssertEqual(calm.samples[i].box.centerX, 0.005 * Double(i), accuracy: 0.002) }
        XCTAssertEqual(jittery.sampleGap.flicks, gap.flicks, accuracy: 2)
    }

    func testKeyframeReduction() {
        // A straight line needs only its ends; a corner is kept.
        let line = (0..<30).map { (time: frameTime($0), value: 0.01 * Double($0)) }
        XCTAssertEqual(KeyframeReducer.reduce(line, tolerance: 0.0001).map(\.time), [frameTime(0), frameTime(29)])
        let corner = (0..<30).map { (time: frameTime($0), value: $0 < 15 ? 0.01 * Double($0) : 0.14) }
        let keys = KeyframeReducer.reduce(corner, tolerance: 0.0001)
        XCTAssertEqual(keys.map(\.time), [frameTime(0), frameTime(14), frameTime(29)])
        // Every value is within the tolerance of the reduced line.
        let wobbly = (0..<100).map { (time: frameTime($0), value: sin(Double($0) / 30)) }
        let reduced = KeyframeReducer.reduce(wobbly, tolerance: 0.01)
        XCTAssertLessThan(reduced.count, 25)
        for p in wobbly { XCTAssertEqual(Keyframe.value(reduced, at: p.time, fallback: 0), p.value, accuracy: 0.0101) }
        XCTAssertEqual(KeyframeReducer.reduce([], tolerance: 0.1), [])
        // Splicing keeps keyframes outside the span.
        let old = [Keyframe(time: frameTime(0), value: 1), Keyframe(time: frameTime(5), value: 2), Keyframe(time: frameTime(20), value: 3)]
        let new = [Keyframe(time: frameTime(3), value: 9), Keyframe(time: frameTime(10), value: 9)]
        XCTAssertEqual(KeyframeReducer.splice(old, new, over: frameTime(3)...frameTime(10)).map(\.time),
                       [frameTime(0), frameTime(3), frameTime(10), frameTime(20)])
    }

    func testMaskFollowsTrack() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        _ = try p.trimStart(clip.id, to: s(1))   // plays media from 1 s
        let mask = try p.addMask(.rectangle, to: clip.id)
        try p.setMaskKeyframe(.centerX, of: mask.id, in: clip.id, at: s(8), value: -1)   // outside the track: kept
        // A box moving right from media time 2 s to 3 s, plus samples before the clip's media (dropped).
        let path = TrackedPath((-40..<31).map { i in
            TrackSample(time: frameTime(i, from: s(2)),
                        box: PictureBox(centerX: 0.01 * Double(i), centerY: 0.1, width: 0.2, height: 0.1))
        })
        try p.followTrack(path, withMask: mask.id, in: clip.id, followSize: true, padding: 0.5)
        let m = p.clip(clip.id)!.masks[0]
        XCTAssertEqual(m.value(.centerX, at: s(2.5)), 0.15, accuracy: 0.001)
        XCTAssertEqual(m.value(.centerY, at: s(2.5)), 0.1, accuracy: 1e-9)
        XCTAssertEqual(m.value(.width, at: s(2.5)), 0.3, accuracy: 1e-9)
        XCTAssertEqual(m.value(.height, at: s(2.5)), 0.15, accuracy: 1e-9)
        XCTAssertEqual(m.centerX.keyframes.first!.time, s(1), "starts where the clip's media starts")
        XCTAssertEqual(m.centerX.keyframes.last!.value, -1, "keyframes outside the track stay")
        XCTAssertLessThan(m.centerX.keyframes.count, 6, "a straight move needs few keyframes")
        XCTAssertEqual(p.problems(), [])

        // Nothing of the path where the clip plays.
        let elsewhere = TrackedPath([TrackSample(time: s(20), box: PictureBox(centerX: 0, centerY: 0, width: 0.1, height: 0.1))])
        XCTAssertThrowsError(try p.followTrack(elsewhere, withMask: mask.id, in: clip.id)) { XCTAssertEqual($0 as? EditError, .outOfRange) }
        XCTAssertThrowsError(try p.followTrack(path, withMask: UUID(), in: clip.id)) { XCTAssertEqual($0 as? EditError, .noSuchMask) }
    }

    func testFacesLinkIntoPaths() {
        // Two faces moving apart, one missed for two frames; a one-frame false find.
        var frames: [DetectedFrame] = []
        for i in 0..<20 {
            var boxes = [PictureBox(centerX: -0.1 - 0.01 * Double(i), centerY: 0, width: 0.1, height: 0.12)]
            if i != 7, i != 8 { boxes.append(PictureBox(centerX: 0.1 + 0.01 * Double(i), centerY: 0.05, width: 0.08, height: 0.1)) }
            if i == 12 { boxes.append(PictureBox(centerX: 0.4, centerY: -0.4, width: 0.05, height: 0.05)) }
            frames.append(DetectedFrame(time: frameTime(i), boxes: boxes.reversed()))
        }
        let paths = FaceTracks.link(frames)
        XCTAssertEqual(paths.count, 2)
        XCTAssertEqual(paths.map(\.samples.count).sorted(), [18, 20])
        for path in paths {
            let xs = path.samples.map(\.box.centerX)
            XCTAssertTrue(xs.allSatisfy { $0 < 0 } || xs.allSatisfy { $0 > 0 }, "each face stays on its own path")
        }
        // A face lost for longer than the gap becomes two paths.
        let split = FaceTracks.link(frames, maxGap: 1)
        XCTAssertEqual(split.count, 3)
    }

    func testRedactionMasks() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        let face = TrackedPath((30..<60).map { TrackSample(time: frameTime($0), box: PictureBox(centerX: 0.2, centerY: -0.1, width: 0.1, height: 0.15)) })
        let masks = try p.addRedactionMasks(for: [face, TrackedPath([])], to: clip.id, amount: 1000)
        XCTAssertEqual(masks.count, 1)
        let m = p.clip(clip.id)!.masks[0]
        XCTAssertEqual(m.mode, .blur)
        XCTAssertEqual(m.amount, Mask.amountRange.upperBound)
        XCTAssertEqual(m.shape, .ellipse)
        XCTAssertEqual(m.value(.width, at: s(1.5)), 0.13, accuracy: 1e-9)
        // Only shown while the face is there.
        XCTAssertEqual(m.value(.opacity, at: s(0.5)), 0)
        XCTAssertEqual(m.value(.opacity, at: s(1)), 1)
        XCTAssertEqual(m.value(.opacity, at: frameTime(59)), 1)
        XCTAssertEqual(m.value(.opacity, at: s(3)), 0)
        XCTAssertEqual(Mask.cutting(p.clip(clip.id)!.masks), [])
        XCTAssertEqual(p.problems(), [])

        // Saved and opened again; a mask from before modes is an ordinary one.
        XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(p)), p)
        let saved = #"{"id":"\#(UUID().uuidString)","shape":"ellipse"}"#
        let old = try JSONDecoder().decode(Mask.self, from: Data(saved.utf8))
        XCTAssertEqual(old.mode, .cut)
        XCTAssertEqual(old.amount, Mask.defaultAmount)
        // updateMask keeps the amount in range.
        try p.updateMask(m.id, in: clip.id) { $0.amount = -5; $0.mode = .pixelate }
        XCTAssertEqual(p.clip(clip.id)!.masks[0].amount, 1)
        XCTAssertEqual(p.clip(clip.id)!.masks[0].mode, .pixelate)
    }

    func testFramePointsAndAttaching() throws {
        // A 1920 × 1080 video in a 1920 × 1080 project with a title on a track above.
        var (p, video, _, _, v1, _) = makeProject()
        let target = try p.append(media: video, toTrack: v1)
        let v2 = p.addTrack(.video)
        let title = try p.insertTitle(TitleContent(text: "Player"), inTrack: v2, at: s(2), duration: s(3))

        // Fit, no move: a picture point is the same point of the frame.
        var at = p.framePoint(of: target, pictureX: 0.25, pictureY: -0.1, at: s(1))
        XCTAssertEqual(at.x, 0.25, accuracy: 1e-12); XCTAssertEqual(at.y, -0.1, accuracy: 1e-12)
        // Scaled by 2 and moved: twice as far from the centre, then moved.
        try p.adjust(target.id) { $0.transform.scale = 2; $0.transform.x = 0.1 }
        at = p.framePoint(of: p.clip(target.id)!, pictureX: 0.25, pictureY: -0.1, at: s(1))
        XCTAssertEqual(at.x, 0.6, accuracy: 1e-12); XCTAssertEqual(at.y, -0.2, accuracy: 1e-12)
        // A quarter turn clockwise takes a point to the right of the centre to below it (in frame pixels).
        try p.adjust(target.id) { $0.transform.scale = 1; $0.transform.x = 0; $0.transform.rotation = 90 }
        at = p.framePoint(of: p.clip(target.id)!, pictureX: 0.25, pictureY: 0, at: s(1))
        XCTAssertEqual(at.x, 0, accuracy: 1e-12); XCTAssertEqual(at.y, 0.25 * 1920 / 1080, accuracy: 1e-12)
        try p.adjust(target.id) { $0.transform.rotation = 0 }

        // The thing moves right by 0.01 a frame through the target's media; the title sits 0.1 above it at 3 s.
        let path = TrackedPath((0..<300).map { TrackSample(time: frameTime($0), box: PictureBox(centerX: -0.5 + 0.004 * Double($0), centerY: 0.2, width: 0.1, height: 0.1)) })
        try p.adjust(title.id) { $0.transform.x = path.box(at: s(3))!.centerX; $0.transform.y = 0.1 }
        try p.attach(title.id, to: path, of: target.id, anchor: s(3))
        let followed = p.clip(title.id)!
        // At the anchor it stays where it was; elsewhere it moves with the thing, keeping the offset.
        XCTAssertEqual(followed.transform(at: s(3)).x, path.box(at: s(3))!.centerX, accuracy: 0.001)
        XCTAssertEqual(followed.transform(at: s(3)).y, 0.1, accuracy: 0.001)
        XCTAssertEqual(followed.transform(at: s(4)).x - followed.transform(at: s(3)).x, 0.004 * 30, accuracy: 0.001)
        // Keyframes in the title's own time (it starts at 2 s on the timeline: its media time 0).
        XCTAssertEqual(followed.keyframes.x.first!.time, .zero)
        XCTAssertEqual(followed.keyframes.x.last!.time, s(3))
        XCTAssertEqual(p.problems(), [])

        // A follower whose media runs at another speed: keyframes go to its own media time.
        var q = p
        let other = try q.insert(media: video, inTrack: v2, at: s(6), linkSound: false)
        _ = try q.setSpeed(other.id, 2)
        try q.attach(other.id, to: path, of: target.id, anchor: s(6))
        let fast = q.clip(other.id)!
        XCTAssertEqual(fast.keyframes.x.first!.time, .zero)
        // The path's last sample is at 299/30 s on the timeline, 3.97 s into the fast clip: 7.93 s of its media.
        XCTAssertEqual(fast.keyframes.x.last!.time.seconds, (299.0 / 30 - 6) * 2, accuracy: 0.001)
        XCTAssertEqual(fast.transform(at: s(7)).x - fast.transform(at: s(6)).x, 0.12, accuracy: 0.002)

        // Not on itself; nothing where the follower plays.
        XCTAssertThrowsError(try p.attach(target.id, to: path, of: target.id, anchor: s(1)))
        XCTAssertThrowsError(try p.attach(title.id, to: TrackedPath([TrackSample(time: s(9), box: PictureBox(centerX: 0, centerY: 0, width: 0.1, height: 0.1))]),
                                          of: target.id, anchor: s(3))) { XCTAssertEqual($0 as? EditError, .outOfRange) }
    }

    func testAttachWithReversedTargetOrFollower() throws {
        for reverseTarget in [false, true] {
            for reverseFollower in [false, true] {
                var (p, video, _, _, v1, _) = makeProject()
                let target = try p.insert(media: video, inTrack: v1, at: .zero, linkSound: false)
                let v2 = p.addTrack(.video)
                let follower = try p.insert(media: video, inTrack: v2, at: .zero, linkSound: false)
                _ = try p.setReversed(target.id, reverseTarget)
                _ = try p.setReversed(follower.id, reverseFollower)
                let path = TrackedPath((0...10).map { i in
                    TrackSample(time: s(Double(i)), box: PictureBox(centerX: Double(i) * 0.02,
                                                                   centerY: 0, width: 0.1, height: 0.1))
                })
                try p.attach(follower.id, to: path, of: target.id, anchor: s(4))
                let attached = try XCTUnwrap(p.clip(follower.id))
                XCTAssertEqual(attached.transform(at: s(4)).x, 0, accuracy: 0.001)
                XCTAssertEqual(attached.transform(at: s(5)).x, reverseTarget ? -0.02 : 0.02, accuracy: 0.001)
                XCTAssertEqual(p.problems(), [])
            }
        }
    }

    func testMaskPathReadsKeyframes() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        let mask = try p.addMask(.rectangle, to: clip.id)
        try p.setMaskKeyframe(.centerX, of: mask.id, in: clip.id, at: s(0), value: 0)
        try p.setMaskKeyframe(.centerX, of: mask.id, in: clip.id, at: s(10), value: 1)
        let path = p.maskPath(mask.id, in: clip.id, step: s(1))!
        XCTAssertEqual(path.samples.count, 11)
        XCTAssertEqual(path.box(at: s(5))!.centerX, 0.5, accuracy: 1e-9)
        XCTAssertNil(p.maskPath(UUID(), in: clip.id, step: s(1)))
    }

    func testAutoReframeIntoATallFrame() throws {
        // A 16:9 video in a 9:16 project.
        var (p, video, _, _, v1, _) = makeProject()
        p.settings = ProjectSettings(width: 1080, height: 1920)
        let clip = try p.append(media: video, toTrack: v1)
        // Filled: the picture is 1920·(16/9)/1080 ≈ 3.16 frame widths wide, so it can move ±1.08 sideways.
        let c = p.clip(clip.id)!
        var filled = c; filled.transform.fit = .fill
        let reach = (1920.0 * (1920.0 / 1080) / 1080 - 1) / 2
        XCTAssertEqual(p.centringPosition(of: filled, pictureX: 0.5, pictureY: 0).x, -reach, accuracy: 1e-9)
        XCTAssertEqual(p.centringPosition(of: filled, pictureX: 0.1, pictureY: 0.3).x, -0.1 * 1920 * (1920.0 / 1080) / 1080, accuracy: 1e-9)
        XCTAssertEqual(p.centringPosition(of: filled, pictureX: 0.1, pictureY: 0.3).y, 0, "no room up and down")

        // The subject walks from the left third to the right third.
        let subject = TrackedPath((0..<300).map { TrackSample(time: frameTime($0), box: PictureBox(centerX: -0.3 + 0.002 * Double($0), centerY: 0.1, width: 0.1, height: 0.1)) })
        try p.autoReframe(clip.id, subject: subject, smoothness: 0)
        let r = p.clip(clip.id)!
        XCTAssertEqual(r.transform.fit, .fill)
        XCTAssertTrue(r.keyframes.y.isEmpty)
        XCTAssertEqual(r.transform.y, 0)
        let w = 1920.0 * (1920.0 / 1080) / 1080
        for t in [s(2), s(5), s(8)] {
            let sx = subject.box(at: t)!.centerX
            XCTAssertEqual(r.transform(at: t).x, -sx * w, accuracy: 0.01, "the subject is in the middle")
        }
        XCTAssertLessThan(r.keyframes.x.count, 20)
        XCTAssertEqual(p.problems(), [])

        // A subject that stays put: no animation. No subject at all: centred.
        let still = TrackedPath((0..<30).map { TrackSample(time: frameTime($0), box: PictureBox(centerX: 0.2, centerY: 0, width: 0.1, height: 0.1)) })
        try p.autoReframe(clip.id, subject: still)
        XCTAssertTrue(p.clip(clip.id)!.keyframes.x.isEmpty)
        XCTAssertEqual(p.clip(clip.id)!.transform.x, -0.2 * w, accuracy: 1e-6)
        try p.autoReframe(clip.id, subject: TrackedPath([]))
        XCTAssertEqual(p.clip(clip.id)!.transform.x, 0)
        XCTAssertEqual(Project.reframeSmoothing(0), 0.15, accuracy: 1e-12)
        XCTAssertEqual(Project.reframeSmoothing(.nan), Project.reframeSmoothing(50))
    }

    func testAutoReframeWithAZoomKeepsTheSubjectsSize() throws {
        var (p, video, _, _, v1, _) = makeProject()
        p.settings = ProjectSettings(width: 1080, height: 1920)
        let clip = try p.append(media: video, toTrack: v1)
        // Filled, the picture is the frame's height: a subject a quarter of it tall, growing to half.
        let subject = TrackedPath((0..<300).map { TrackSample(time: frameTime($0), box: PictureBox(centerX: 0.1, centerY: 0, width: 0.1, height: 0.25 + 0.25 * Double($0) / 299)) })
        try p.autoReframe(clip.id, subject: subject, smoothness: 0, zoom: 0.5)
        let r = p.clip(clip.id)!
        for t in [s(2), s(5), s(8)] {
            let h = subject.box(at: t)!.height
            XCTAssertEqual(r.transform(at: t).scale, 0.5 / h, accuracy: 0.02, "the subject fills half the frame's height")
            // Still in the middle at that scale.
            XCTAssertEqual(r.transform(at: t).x, -0.1 * 1920 * (1920.0 / 1080) / 1080 * r.transform(at: t).scale, accuracy: 0.03)
        }
        XCTAssertFalse(r.keyframes.scale.isEmpty)
        XCTAssertLessThan(r.keyframes.scale.count, 30)
        XCTAssertEqual(p.problems(), [])
        // Never smaller than filling the frame, never more than 4×; out-of-range shares are brought in.
        let big = TrackedPath((0..<30).map { TrackSample(time: frameTime($0), box: PictureBox(centerX: 0, centerY: 0, width: 0.5, height: 0.95)) })
        try p.autoReframe(clip.id, subject: big, zoom: 0.5)
        XCTAssertEqual(p.clip(clip.id)!.transform.scale, 1, accuracy: 1e-9)
        XCTAssertTrue(p.clip(clip.id)!.keyframes.scale.isEmpty)
        let tiny = TrackedPath((0..<30).map { TrackSample(time: frameTime($0), box: PictureBox(centerX: 0, centerY: 0, width: 0.01, height: 0.01)) })
        try p.autoReframe(clip.id, subject: tiny, zoom: 7)
        XCTAssertEqual(p.clip(clip.id)!.transform.scale, 4, accuracy: 1e-9)
        // Without a zoom the scale is left alone.
        try p.autoReframe(clip.id, subject: subject, smoothness: 0)
        XCTAssertEqual(p.clip(clip.id)!.transform.scale, 4, accuracy: 1e-9)
        // Nothing to follow: centred, at the plain fill.
        try p.autoReframe(clip.id, subject: TrackedPath([]), zoom: 0.5)
        XCTAssertEqual(p.clip(clip.id)!.transform.scale, 1)
    }
}
