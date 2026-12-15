import XCTest
@testable import EditorCore

final class BlendAndMaskTests: XCTestCase {
    func testDefaultsAndTitles() {
        XCTAssertEqual(BlendMode.allCases.count, 17)
        XCTAssertEqual(Set(BlendMode.allCases.map(\.title)).count, 17)
        for p in MaskParameter.allCases {
            XCTAssertTrue(p.range.contains(p.defaultValue), p.rawValue)
            XCTAssertFalse(p.title.isEmpty)
        }
        let mask = Mask(shape: .ellipse)
        XCTAssertFalse(mask.inverted)
        XCTAssertFalse(mask.isAnimated)
        for p in MaskParameter.allCases { XCTAssertEqual(mask.value(p, at: .zero), p.defaultValue) }
        var wild = mask
        wild.width = Animatable(value: 99)
        wild.feather = Animatable(value: .nan)
        XCTAssertEqual(wild.value(.width, at: .zero), 4)
        XCTAssertEqual(wild.value(.feather, at: .zero), 20)
    }

    func testRoundTripAndOldFiles() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        try p.setBlendMode(.screen, of: clip.id)
        let mask = try p.addMask(.rectangle, to: clip.id)
        try p.updateMask(mask.id, in: clip.id) { $0.inverted = true; $0.roundness.value = 0.3 }
        try p.setMaskKeyframe(.centerX, of: mask.id, in: clip.id, at: s(1), value: -0.2, easing: .easeInOut)
        try p.setMaskKeyframe(.centerX, of: mask.id, in: clip.id, at: s(3), value: 0.2)
        XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(p)), p)
        XCTAssertEqual(p.problems(), [])

        // A file from before blend modes and masks.
        var json = try JSONSerialization.jsonObject(with: ProjectFile.encode(p)) as! [String: Any]
        var tracks = json["tracks"] as! [[String: Any]]
        var clips = tracks[0]["clips"] as! [[String: Any]]
        XCTAssertEqual(clips[0]["blendMode"] as? String, "screen")
        for key in ["blendMode", "masks"] { clips[0][key] = nil }
        tracks[0]["clips"] = clips
        json["tracks"] = tracks
        let old = try ProjectFile.decode(JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(old.tracks[0].clips[0].blendMode, .normal)
        XCTAssertEqual(old.tracks[0].clips[0].masks, [])

        // A mask saved before a number existed opens with that number at its default.
        let id = UUID()
        let saved = #"{"id":"\#(id.uuidString)","shape":"ellipse","width":{"value":0.8,"keyframes":[]}}"#
        let decoded = try JSONDecoder().decode(Mask.self, from: Data(saved.utf8))
        XCTAssertEqual(decoded.id, id)
        XCTAssertFalse(decoded.inverted)
        XCTAssertEqual(decoded.value(.width, at: .zero), 0.8)
        XCTAssertEqual(decoded.value(.height, at: .zero), 0.5)
        XCTAssertEqual(decoded.value(.opacity, at: .zero), 1)
    }

    func testEditsAndRefusals() throws {
        var (p, video, audio, image, v1, a1) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        let still = try p.append(media: image, toTrack: v1)
        let sound = try p.append(media: audio, toTrack: a1)
        XCTAssertThrowsError(try p.setBlendMode(.multiply, of: sound.id)) { XCTAssertEqual($0 as? EditError, .wrongTrackKind) }
        XCTAssertThrowsError(try p.addMask(.ellipse, to: sound.id)) { XCTAssertEqual($0 as? EditError, .wrongTrackKind) }
        XCTAssertThrowsError(try p.addMask(.ellipse, to: UUID())) { XCTAssertEqual($0 as? EditError, .noSuchClip) }
        try p.setBlendMode(.add, of: still.id)
        XCTAssertEqual(p.clip(still.id)?.blendMode, .add)

        let a = try p.addMask(.ellipse, to: clip.id)
        let b = try p.addMask(.rectangle, to: clip.id)
        XCTAssertEqual(p.clip(clip.id)?.masks.map(\.id), [a.id, b.id])
        XCTAssertThrowsError(try p.removeMask(a.id, from: still.id)) { XCTAssertEqual($0 as? EditError, .noSuchMask) }
        try p.removeMask(a.id, from: clip.id)
        XCTAssertEqual(p.clip(clip.id)?.masks.map(\.id), [b.id])

        // Locked: nothing changes.
        p.tracks[0].locked = true
        let locked = p
        XCTAssertThrowsError(try p.setBlendMode(.darken, of: clip.id)) { XCTAssertEqual($0 as? EditError, .trackLocked) }
        XCTAssertThrowsError(try p.addMask(.ellipse, to: clip.id)) { XCTAssertEqual($0 as? EditError, .trackLocked) }
        XCTAssertThrowsError(try p.removeMask(b.id, from: clip.id)) { XCTAssertEqual($0 as? EditError, .trackLocked) }
        XCTAssertThrowsError(try p.updateMask(b.id, in: clip.id) { $0.inverted = true })
        XCTAssertThrowsError(try p.setMaskKeyframe(.width, of: b.id, in: clip.id, at: s(1), value: 1))
        XCTAssertThrowsError(try p.removeMaskKeyframe(.width, of: b.id, in: clip.id, at: s(1)))
        XCTAssertThrowsError(try p.setMaskParameter(.width, of: b.id, in: clip.id, to: 1, at: nil))
        XCTAssertEqual(p, locked)
        p.tracks[0].locked = false

        // Adjust leaves blend mode and masks alone.
        try p.adjust(clip.id) { $0.blendMode = .hue; $0.masks = [] }
        XCTAssertEqual(p.clip(clip.id)?.blendMode, .normal)
        XCTAssertEqual(p.clip(clip.id)?.masks.map(\.id), [b.id])
        XCTAssertEqual(p.problems(), [])
    }

    func testUpdateMaskClamps() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        let m = try p.addMask(.rectangle, to: clip.id)
        try p.setMaskKeyframe(.opacity, of: m.id, in: clip.id, at: s(1), value: 0.5)
        try p.updateMask(m.id, in: clip.id) {
            $0.id = UUID()
            $0.shape = .ellipse
            $0.inverted = true
            $0.width.value = 10
            $0.height.value = -1
            $0.feather.value = .infinity
            $0.rotation.value = 90
            $0.roundness.value = 3
            $0.opacity.keyframes = [Keyframe(time: s(2), value: 9), Keyframe(time: s(1), value: 9)]
        }
        let mask = p.clip(clip.id)!.masks[0]
        XCTAssertEqual(mask.id, m.id)
        XCTAssertEqual(mask.shape, .ellipse)
        XCTAssertTrue(mask.inverted)
        XCTAssertEqual(mask.width.value, 4)
        XCTAssertEqual(mask.height.value, 0)
        XCTAssertEqual(mask.feather.value, 20)
        XCTAssertEqual(mask.rotation.value, 90)
        XCTAssertEqual(mask.roundness.value, 1)
        XCTAssertEqual(mask.opacity.keyframes, [Keyframe(time: s(1), value: 0.5)])
        try p.setMaskParameter(.centerY, of: m.id, in: clip.id, to: -50, at: nil)
        XCTAssertEqual(p.clip(clip.id)!.masks[0].centerY.value, -2)
        XCTAssertThrowsError(try p.setMaskParameter(.centerY, of: m.id, in: clip.id, to: .nan, at: nil))
        XCTAssertThrowsError(try p.setMaskKeyframe(.width, of: m.id, in: clip.id, at: s(1), value: .nan))
        XCTAssertEqual(p.problems(), [])
    }

    func testKeyframedMaskValues() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        let m = try p.addMask(.ellipse, to: clip.id)
        try p.setMaskKeyframe(.width, of: m.id, in: clip.id, at: s(2), value: 0.2)
        try p.setMaskKeyframe(.width, of: m.id, in: clip.id, at: s(4), value: 9)   // kept at 4
        var mask = p.clip(clip.id)!.masks[0]
        XCTAssertTrue(mask.isAnimated)
        XCTAssertEqual(mask.value(.width, at: s(1)), 0.2)
        XCTAssertEqual(mask.value(.width, at: s(3)), 2.1, accuracy: 1e-9)
        XCTAssertEqual(mask.value(.width, at: s(5)), 4)
        // With keyframes, setting a number sets the keyframe at that time.
        try p.setMaskParameter(.width, of: m.id, in: clip.id, to: 1, at: s(4))
        XCTAssertEqual(p.clip(clip.id)!.masks[0].width.keyframes.map(\.value), [0.2, 1])
        XCTAssertThrowsError(try p.setMaskParameter(.width, of: m.id, in: clip.id, to: 1, at: nil))
        XCTAssertThrowsError(try p.setMaskKeyframe(.width, of: m.id, in: clip.id, at: s(30), value: 1)) {
            XCTAssertEqual($0 as? EditError, .outOfRange)
        }
        // Off the frame grid lands on a frame; near an existing one changes it.
        try p.setMaskKeyframe(.width, of: m.id, in: clip.id, at: s(4.001), value: 0.7)
        XCTAssertEqual(p.clip(clip.id)!.masks[0].width.keyframes.map(\.value), [0.2, 0.7])
        try p.removeMaskKeyframe(.width, of: m.id, in: clip.id, at: s(4))
        try p.removeMaskKeyframe(.width, of: m.id, in: clip.id, at: s(2))
        mask = p.clip(clip.id)!.masks[0]
        XCTAssertFalse(mask.isAnimated)
        XCTAssertEqual(mask.width.value, 0.2)   // the last one's value stays
        try p.setMaskKeyframe(.rotation, of: m.id, in: clip.id, at: s(1), value: 45)
        try p.clearMaskKeyframes(.rotation, of: m.id, in: clip.id)
        XCTAssertEqual(p.clip(clip.id)!.masks[0].rotation, Animatable(value: 0))
        XCTAssertEqual(p.problems(), [])
    }

    func testCoverageAndCombining() {
        var m = Mask(shape: .rectangle)
        m.feather.value = 0
        // A 200×100 picture: the rectangle covers 50…150 × 25…75.
        func cover(_ x: Double, _ y: Double) -> Double { m.coverage(x: x, y: y, pictureWidth: 200, pictureHeight: 100, at: .zero) }
        XCTAssertEqual(cover(100, 50), 1)
        XCTAssertEqual(cover(60, 30), 1)
        XCTAssertEqual(cover(40, 50), 0)
        XCTAssertEqual(cover(100, 80), 0)
        XCTAssertEqual(cover(50, 50), 0.5, accuracy: 1e-9)   // on the edge
        // Moved right by a quarter of the picture.
        m.centerX.value = 0.25
        XCTAssertEqual(cover(160, 50), 1)
        XCTAssertEqual(cover(60, 50), 0)
        // Turned a quarter: now 50 wide and 100 high around (150, 50).
        m.rotation.value = 90
        XCTAssertEqual(cover(150, 10), 1)
        XCTAssertEqual(cover(110, 50), 0)
        m.opacity.value = 0.5
        XCTAssertEqual(cover(150, 50), 0.5)

        var e = Mask(shape: .ellipse)
        e.feather.value = 0
        func ellipse(_ x: Double, _ y: Double) -> Double { e.coverage(x: x, y: y, pictureWidth: 200, pictureHeight: 100, at: .zero) }
        XCTAssertEqual(ellipse(100, 50), 1)
        XCTAssertEqual(ellipse(145, 50), 1)
        XCTAssertEqual(ellipse(55, 30), 0)     // a corner of the box is outside the ellipse
        // Feather: soft across the edge, centred on it.
        e.feather.value = 20
        XCTAssertEqual(ellipse(150, 50), 0.5, accuracy: 0.02)
        XCTAssertGreaterThan(ellipse(145, 50), 0.5)
        XCTAssertLessThan(ellipse(145, 50), 1)
        XCTAssertEqual(ellipse(165, 50), 0)
        // Feather scaled for a picture twice as large as a 1080 frame wants.
        XCTAssertGreaterThan(e.coverage(x: 162, y: 50, pictureWidth: 200, pictureHeight: 100, featherScale: 2, at: .zero), 0)

        XCTAssertEqual(Mask.combine([]), 1)
        XCTAssertEqual(Mask.combine([(false, 0.3), (false, 0.8)]), 0.8)
        XCTAssertEqual(Mask.combine([(true, 0.25)]), 0.75)
        XCTAssertEqual(Mask.combine([(false, 1), (true, 1)]), 0)
        XCTAssertEqual(Mask.combine([(false, 0), (true, 0)]), 0)
    }

    func testSplitDuplicateDetachKeepMasksApart() throws {
        var (p, video, _, image, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        try p.setBlendMode(.overlay, of: clip.id)
        let m = try p.addMask(.ellipse, to: clip.id)
        try p.setMaskKeyframe(.centerX, of: m.id, in: clip.id, at: s(2), value: -0.5)
        try p.setMaskKeyframe(.centerX, of: m.id, in: clip.id, at: s(6), value: 0.5)
        let original = p.clip(clip.id)!

        let halves = try p.split(clip.id, at: s(4))
        let left = p.clip(halves.left)!, right = p.clip(halves.right)!
        XCTAssertEqual(left.masks, original.masks)
        XCTAssertNotEqual(right.masks[0].id, left.masks[0].id)
        XCTAssertEqual(right.blendMode, .overlay)
        // Keyframes stay on the picture: the right half at 5 s is where the clip was at 5 s.
        XCTAssertEqual(right.masks[0].value(.centerX, at: right.sourceTime(at: s(5))),
                       original.masks[0].value(.centerX, at: original.sourceTime(at: s(5))), accuracy: 1e-9)
        try p.setSpeed(halves.right, 2)
        let fast = p.clip(halves.right)!
        let at = fast.start + (s(5) - fast.sourceStart).scaled(by: 0.5)
        XCTAssertEqual(fast.masks[0].value(.centerX, at: fast.sourceTime(at: at)), 0.25, accuracy: 1e-6)

        let copy = try p.duplicate(halves.left)
        XCTAssertEqual(copy.masks.count, 1)
        XCTAssertNotEqual(copy.masks[0].id, m.id)
        XCTAssertEqual(copy.blendMode, .overlay)

        let sound = try p.detachAudio(halves.left)
        XCTAssertEqual(sound.masks, [])
        XCTAssertEqual(sound.blendMode, .normal)

        // Overwriting inside a clip cuts it in two: the second piece gets new mask ids.
        try p.insert(media: image, inTrack: v1, at: s(1), mode: .overwrite)
        XCTAssertEqual(p.problems(), [])
    }

    func testProblemsSeeBrokenMasks() throws {
        var (p, video, audio, _, v1, a1) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        try p.append(media: audio, toTrack: a1)
        try p.addMask(.rectangle, to: clip.id)
        XCTAssertEqual(p.problems(), [])
        var broken = p
        broken.tracks[0].clips[0].masks.append(p.clip(clip.id)!.masks[0])
        XCTAssertFalse(broken.problems().isEmpty)
        broken = p
        broken.tracks[0].clips[0].masks[0].width.value = 7
        XCTAssertFalse(broken.problems().isEmpty)
        broken = p
        broken.tracks[0].clips[0].masks[0].opacity.keyframes = [Keyframe(time: s(2), value: 1), Keyframe(time: s(1), value: 1)]
        XCTAssertFalse(broken.problems().isEmpty)
        broken = p
        broken.tracks[1].clips[0].masks = [Mask(shape: .ellipse)]
        XCTAssertFalse(broken.problems().isEmpty)
        broken = p
        broken.tracks[1].clips[0].blendMode = .multiply
        XCTAssertFalse(broken.problems().isEmpty)
    }
}
