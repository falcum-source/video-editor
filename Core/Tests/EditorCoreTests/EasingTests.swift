import XCTest
@testable import EditorCore

final class EasingTests: XCTestCase {
    let grid = stride(from: 0.0, through: 1.0, by: 0.01).map { $0 }

    func testEveryCurveStartsAtZeroAndEndsAtOne() {
        let curves = Easing.allCases + [.curve(x1: 0.25, y1: 0.1, x2: 0.25, y2: 1), .curve(x1: 0.3, y1: -0.8, x2: 0.7, y2: 1.9),
                                        .curve(x1: 0, y1: 0, x2: 1, y2: 1), .curve(x1: 1, y1: 0, x2: 0, y2: 1)]
        for e in curves {
            XCTAssertEqual(e.progress(0), 0, "\(e)")
            XCTAssertEqual(e.progress(1), 1, "\(e)")
            // Outside 0…1 or not a number: the nearest end, never something wild.
            XCTAssertEqual(e.progress(-2), 0, "\(e)")
            XCTAssertEqual(e.progress(5), 1, "\(e)")
            XCTAssertEqual(e.progress(.nan), 0, "\(e)")
            for t in grid { XCTAssertTrue(e.progress(t).isFinite, "\(e) at \(t)") }
        }
        XCTAssertEqual(Easing.allCases, [.linear, .hold, .easeIn, .easeOut, .easeInOut])
        XCTAssertEqual(Set(Easing.allCases.map(\.title)).count, 5)
        XCTAssertEqual(Easing.curve(x1: 0, y1: 0, x2: 1, y2: 1).title, "Custom")
        XCTAssertTrue(Easing.curve(x1: 0, y1: 0, x2: 1, y2: 1).isCustom)
        XCTAssertFalse(Easing.easeIn.isCustom)
    }

    func testNamedCurves() {
        for t in grid {
            XCTAssertEqual(Easing.linear.progress(t), t, accuracy: 1e-12)
            XCTAssertEqual(Easing.easeIn.progress(t), t * t, accuracy: 1e-12)
            XCTAssertEqual(Easing.easeOut.progress(t), 1 - (1 - t) * (1 - t), accuracy: 1e-12)
            // Unchanged from before custom curves, so older projects move as they did.
            XCTAssertEqual(Easing.easeInOut.progress(t), t * t * (3 - 2 * t), accuracy: 1e-12)
            XCTAssertEqual(Easing.hold.progress(t), t < 1 ? 0 : 1)
            // Ease in is slow at first, ease out fast at first.
            XCTAssertLessThanOrEqual(Easing.easeIn.progress(t), t + 1e-12)
            XCTAssertGreaterThanOrEqual(Easing.easeOut.progress(t), t - 1e-12)
        }
    }

    func testControlPointsDrawTheNamedCurvesExactly() {
        XCTAssertNil(Easing.hold.controlPoints)
        for e in Easing.allCases where e != .hold {
            let h = e.controlPoints!
            let custom = Easing.curve(x1: h.x1, y1: h.y1, x2: h.x2, y2: h.y2)
            for t in grid { XCTAssertEqual(custom.progress(t), e.progress(t), accuracy: 1e-7, "\(e) at \(t)") }
        }
        let c = Easing.curve(x1: 0.1, y1: 0.2, x2: 0.3, y2: 0.4).controlPoints!
        XCTAssertEqual([c.x1, c.y1, c.x2, c.y2], [0.1, 0.2, 0.3, 0.4])
    }

    func testKnownCSSPoints() {
        // CSS `ease` at half way, as browsers compute it.
        let ease = Easing.curve(x1: 0.25, y1: 0.1, x2: 0.25, y2: 1)
        XCTAssertEqual(ease.progress(0.5), 0.802403387584857, accuracy: 1e-6)
        XCTAssertEqual(ease.progress(0.25), 0.4085105914, accuracy: 1e-6)
        // CSS `ease-in-out` and the extreme S-curve are symmetric: half way at half time.
        XCTAssertEqual(Easing.curve(x1: 0.42, y1: 0, x2: 0.58, y2: 1).progress(0.5), 0.5, accuracy: 1e-9)
        XCTAssertEqual(Easing.curve(x1: 1, y1: 0, x2: 0, y2: 1).progress(0.5), 0.5, accuracy: 1e-6)
        // Handles on the diagonal are a straight line.
        for t in grid { XCTAssertEqual(Easing.curve(x1: 0.2, y1: 0.2, x2: 0.9, y2: 0.9).progress(t), t, accuracy: 1e-7) }
    }

    func testCurvesWithHandlesInsideNeverGoBack() {
        let handles: [(Double, Double, Double, Double)] = [
            (0.25, 0.1, 0.25, 1), (0.42, 0, 1, 1), (0, 0, 0.58, 1), (1, 0, 0, 1), (0, 1, 1, 0), (0, 0, 0, 0),
            (1, 1, 1, 1), (0.99, 0.01, 0.01, 0.99), (0.5, 0, 0.5, 1),
        ]
        for (x1, y1, x2, y2) in handles {
            let e = Easing.curve(x1: x1, y1: y1, x2: x2, y2: y2)
            for (a, b) in zip(grid, grid.dropFirst()) {
                XCTAssertLessThanOrEqual(e.progress(a), e.progress(b) + 1e-6, "\(e) at \(a)")
                XCTAssertTrue((-1e-9...1 + 1e-9).contains(e.progress(b)), "\(e) at \(b)")
            }
        }
    }

    func testHandlesAreKeptInBounds() {
        XCTAssertEqual(Easing.curve(x1: -1, y1: -5, x2: 3, y2: 9), .cubicBezier(x1: 0, y1: -1, x2: 1, y2: 2))
        XCTAssertEqual(Easing.curve(x1: .nan, y1: 0.5, x2: 0.5, y2: 0.5), .cubicBezier(x1: 0, y1: 0, x2: 1, y2: 1))
        XCTAssertEqual(Easing.curve(x1: 0.5, y1: .infinity, x2: 0.5, y2: 0.5), .cubicBezier(x1: 0, y1: 0, x2: 1, y2: 1))
        // A curve made without `curve(…)` is still read inside the bounds.
        let wild = Easing.cubicBezier(x1: 7, y1: 0, x2: -7, y2: 1)
        XCTAssertEqual(wild.progress(0.5), Easing.curve(x1: 1, y1: 0, x2: 0, y2: 1).progress(0.5), accuracy: 1e-9)
        XCTAssertEqual(Easing.cubicBezier(x1: .nan, y1: 0, x2: 1, y2: 1).progress(0.3), 0.3, accuracy: 1e-9)
        XCTAssertEqual(Keyframe(time: .zero, value: 0, easing: wild).easing, .cubicBezier(x1: 1, y1: 0, x2: 0, y2: 1))
    }

    func testOvershootStaysInsideWhatASettingCanBe() throws {
        let bounce = Easing.curve(x1: 0.3, y1: 1.8, x2: 0.7, y2: 1.8)
        XCTAssertGreaterThan(bounce.progress(0.5), 1)
        let a = Animatable(value: 0, keyframes: [Keyframe(time: s(0), value: 0, easing: bounce),
                                                 Keyframe(time: s(1), value: 10)])
        XCTAssertGreaterThan(a.value(at: s(0.5)), 10)

        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        try p.setKeyframe(.opacity, of: clip.id, at: s(1), value: 0, easing: bounce)
        try p.setKeyframe(.opacity, of: clip.id, at: s(2), value: 1)
        try p.setKeyframe(.volume, of: clip.id, at: s(1), value: 1, easing: .curve(x1: 0.3, y1: -0.9, x2: 0.7, y2: -0.9))
        try p.setKeyframe(.volume, of: clip.id, at: s(2), value: 0)
        let c = p.clip(clip.id)!
        XCTAssertEqual(c.opacity(at: s(1.5)), 1)
        XCTAssertEqual(c.opacity(at: s(1.1)), bounce.progress(0.1), accuracy: 1e-6)
        for point in c.loudness() { XCTAssertGreaterThanOrEqual(point.gain, 0) }
        XCTAssertEqual(p.problems(), [])

        let mask = try p.addMask(.ellipse, to: clip.id)
        try p.setMaskKeyframe(.opacity, of: mask.id, in: clip.id, at: s(1), value: 0, easing: bounce)
        try p.setMaskKeyframe(.opacity, of: mask.id, in: clip.id, at: s(2), value: 1)
        XCTAssertEqual(p.clip(clip.id)!.masks[0].value(.opacity, at: s(1.5)), 1)
    }

    // MARK: Saving

    func testOldEasingsAreSavedAsBefore() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        for (e, word) in [(Easing.linear, "linear"), (.hold, "hold"), (.easeInOut, "easeInOut"), (.easeIn, "easeIn"),
                          (.easeOut, "easeOut")] {
            let key = Keyframe(time: Time(flicks: 7), value: 0.5, easing: e)
            let json = String(data: try encoder.encode(key), encoding: .utf8)!
            XCTAssertEqual(json, #"{"easing":"\#(word)","time":7,"value":0.5}"#)
        }
        let custom = Keyframe(time: Time(flicks: 7), value: 0.5, easing: .curve(x1: 0.25, y1: 0.1, x2: 0.25, y2: 1))
        XCTAssertEqual(String(data: try encoder.encode(custom), encoding: .utf8)!,
                       #"{"easing":{"cubicBezier":{"x1":0.25,"x2":0.25,"y1":0.1,"y2":1}},"time":7,"value":0.5}"#)
    }

    func testOldAndNewFilesOpen() throws {
        func open(_ easing: String) throws -> Easing {
            try JSONDecoder().decode(Keyframe.self, from: Data(#"{"time":0,"value":1,"easing":\#(easing)}"#.utf8)).easing
        }
        XCTAssertEqual(try open(#""linear""#), .linear)
        XCTAssertEqual(try open(#""hold""#), .hold)
        XCTAssertEqual(try open(#""easeInOut""#), .easeInOut)
        XCTAssertEqual(try open(#""easeIn""#), .easeIn)
        XCTAssertEqual(try open(#""easeOut""#), .easeOut)
        XCTAssertEqual(try open(#"{"cubicBezier":{"x1":0.1,"y1":0.2,"x2":0.3,"y2":0.4}}"#),
                       .cubicBezier(x1: 0.1, y1: 0.2, x2: 0.3, y2: 0.4))
        // Handles out of bounds in a file are brought inside.
        XCTAssertEqual(try open(#"{"cubicBezier":{"x1":-1,"y1":5,"x2":2,"y2":-4}}"#),
                       .cubicBezier(x1: 0, y1: 2, x2: 1, y2: -1))
        // A curve from a newer app opens as a straight line instead of the project failing to open.
        XCTAssertEqual(try open(#""spring""#), .linear)
        XCTAssertThrowsError(try open(#"{"cubicBezier":{"x1":0.1}}"#))
        XCTAssertThrowsError(try open("3"))
    }

    func testProjectRoundTripWithEveryEasing() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        let all = Easing.allCases + [.curve(x1: 0.25, y1: 0.1, x2: 0.25, y2: 1), .curve(x1: 0.3, y1: -1, x2: 0.7, y2: 2)]
        for (i, e) in all.enumerated() {
            try p.setKeyframe(.x, of: clip.id, at: s(Double(i)), value: Double(i) / 10, easing: e)
        }
        let effect = try p.addEffect(.gaussianBlur, to: clip.id)
        let key = effect.kind.parameters[0].key
        try p.setKeyframing(true, parameter: key, of: effect.id, in: clip.id, at: s(1))
        try p.setEffectKeyframeEasing(all.last!, parameter: key, of: effect.id, in: clip.id, at: s(1))
        let decoded = try ProjectFile.decode(ProjectFile.encode(p))
        XCTAssertEqual(decoded, p)
        XCTAssertEqual(decoded.clip(clip.id)!.keyframes.x.map(\.easing), all)
        XCTAssertEqual(decoded.clip(clip.id)!.effects[0].parameters[key]!.keyframes[0].easing, all.last!)
    }

    // MARK: Changing a keyframe's easing

    func testMaskKeyframeEasingKeepsTheValue() throws {
        var (p, video, _, _, v1, _) = makeProject()
        p.settings.frameRate = .ntsc30
        let clip = try p.append(media: video, toTrack: v1)
        let mask = try p.addMask(.rectangle, to: clip.id)
        try p.setMaskKeyframe(.width, of: mask.id, in: clip.id, at: s(1), value: 0.2)
        try p.setMaskKeyframe(.width, of: mask.id, in: clip.id, at: s(3), value: 0.6)
        let before = p

        var history = History(p)
        // A time a little off the keyframe's frame still finds it.
        let custom = Easing.curve(x1: 0.25, y1: 0.1, x2: 0.25, y2: 1)
        try history.perform("Keyframe easing") {
            try $0.setMaskKeyframeEasing(custom, parameter: .width, of: mask.id, in: clip.id, at: s(1) + Time(flicks: 1000))
        }
        let keys = history.project.clip(clip.id)!.masks[0][.width].keyframes
        XCTAssertEqual(keys.map(\.easing), [custom, .linear])
        XCTAssertEqual(keys.map(\.value), before.clip(clip.id)!.masks[0][.width].keyframes.map(\.value))
        let m = history.project.clip(clip.id)!.masks[0]
        let mid = keys[0].time + (keys[1].time - keys[0].time).scaled(by: 0.5)
        XCTAssertEqual(m.value(.width, at: mid), 0.2 + 0.4 * custom.progress(0.5), accuracy: 1e-6)
        XCTAssertEqual(history.project.problems(), [])
        // One undo step brings it back.
        XCTAssertEqual(history.undoName, "Keyframe easing")
        XCTAssertTrue(history.undo())
        XCTAssertEqual(history.project, before)
        XCTAssertFalse(history.canUndo)

        // Where there is no keyframe nothing changes; another parameter isn't touched.
        try p.setMaskKeyframeEasing(.hold, parameter: .width, of: mask.id, in: clip.id, at: s(2))
        try p.setMaskKeyframeEasing(.hold, parameter: .height, of: mask.id, in: clip.id, at: s(1))
        XCTAssertEqual(p, before)
        // Out-of-bounds handles are kept inside.
        try p.setMaskKeyframeEasing(.cubicBezier(x1: 5, y1: 0, x2: 1, y2: 1), parameter: .width, of: mask.id,
                                    in: clip.id, at: s(3))
        XCTAssertEqual(p.clip(clip.id)!.masks[0][.width].keyframes[1].easing, .cubicBezier(x1: 1, y1: 0, x2: 1, y2: 1))

        XCTAssertThrowsError(try p.setMaskKeyframeEasing(.hold, parameter: .width, of: UUID(), in: clip.id, at: s(1)))
        XCTAssertThrowsError(try p.setMaskKeyframeEasing(.hold, parameter: .width, of: mask.id, in: UUID(), at: s(1)))
        p.tracks[0].locked = true
        let locked = p
        XCTAssertThrowsError(try p.setMaskKeyframeEasing(.hold, parameter: .width, of: mask.id, in: clip.id, at: s(1)))
        XCTAssertEqual(p, locked)
    }

    func testClipKeyframeEasingKeepsTheValue() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        _ = try p.setSpeed(clip.id, 2)
        try p.setKeyframe(.scale, of: clip.id, at: s(1), value: 2)
        try p.setKeyframe(.scale, of: clip.id, at: s(3), value: 4)
        let before = p.clip(clip.id)!.keyframes.scale
        try p.setKeyframeEasing(.easeOut, property: .scale, of: clip.id, at: s(1))
        let after = p.clip(clip.id)!.keyframes.scale
        XCTAssertEqual(after.map(\.easing), [.easeOut, .linear])
        XCTAssertEqual(after.map(\.value), before.map(\.value))
        XCTAssertEqual(after.map(\.time), before.map(\.time))
        XCTAssertEqual(p.clip(clip.id)!.value(of: .scale, at: s(2)), 2 + 2 * 0.75, accuracy: 1e-9)
        // No keyframe there: nothing changes.
        let same = p
        try p.setKeyframeEasing(.hold, property: .scale, of: clip.id, at: s(2))
        try p.setKeyframeEasing(.hold, property: .x, of: clip.id, at: s(1))
        XCTAssertEqual(p, same)
        XCTAssertThrowsError(try p.setKeyframeEasing(.hold, property: .scale, of: UUID(), at: s(1)))
    }

    func testEffectAndSoundFollowTheCurve() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        try p.setKeyframe(.volume, of: clip.id, at: s(1), value: 0, easing: .easeIn)
        try p.setKeyframe(.volume, of: clip.id, at: s(2), value: 1, easing: .curve(x1: 0.25, y1: 0.1, x2: 0.25, y2: 1))
        try p.setKeyframe(.volume, of: clip.id, at: s(3), value: 0.5)
        let c = p.clip(clip.id)!
        XCTAssertEqual(c.volume(at: s(1.5)), 0.25, accuracy: 1e-9)
        XCTAssertEqual(c.volume(at: s(2.5)), 1 - 0.5 * 0.802403387584857, accuracy: 1e-6)
        let points = c.loudness()
        for range in [(s(1), s(2)), (s(2), s(3))] {
            let between = points.filter { $0.time > range.0 && $0.time < range.1 }
            XCTAssertGreaterThan(between.count, 10)
            for point in between { XCTAssertEqual(point.gain, c.volume(at: point.time), accuracy: 1e-9) }
        }

        let effect = try p.addEffect(.gaussianBlur, to: clip.id)
        let parameter = effect.kind.parameters[0]
        try p.setKeyframing(true, parameter: parameter.key, of: effect.id, in: clip.id, at: s(1))
        try p.setEffectParameter(parameter.key, of: effect.id, in: clip.id, to: parameter.range.lowerBound, at: s(1))
        try p.setEffectParameter(parameter.key, of: effect.id, in: clip.id, to: parameter.range.upperBound, at: s(3))
        try p.setEffectKeyframeEasing(.easeOut, parameter: parameter.key, of: effect.id, in: clip.id, at: s(1))
        let e = p.clip(clip.id)!.effects[0]
        let span = parameter.range.upperBound - parameter.range.lowerBound
        XCTAssertEqual(e.value(parameter.key, at: c.sourceTime(at: s(2))), parameter.range.lowerBound + span * 0.75,
                       accuracy: 1e-9)
    }
}

/// Speed ramps read the same curves (TimeRemap.swift): each shape's area must be the integral of the shape.
final class RampEasingTests: XCTestCase {
    func testEveryCurveAreaIsTheIntegralOfItsShape() {
        let curves: [Easing] = Easing.allCases + [.curve(x1: 0.25, y1: 0.1, x2: 0.25, y2: 1), .curve(x1: 0.7, y1: -0.5, x2: 0.3, y2: 1.6)]
        for easing in curves {
            for u in [0.0, 0.1, 0.5, 0.93, 1.0] {
                let n = 2000, h = u / Double(n)
                var sum = 0.0
                for i in 0..<n { sum += easing.rampShape((Double(i) + 0.5) * h) * h }
                XCTAssertEqual(easing.rampArea(u), sum, accuracy: 1e-6, "\(easing) at \(u)")
            }
            XCTAssertEqual(easing.rampShape(0), 0, accuracy: 1e-9)
            if easing != .hold { XCTAssertEqual(easing.rampShape(1), 1, accuracy: 1e-9) }
        }
    }
}
