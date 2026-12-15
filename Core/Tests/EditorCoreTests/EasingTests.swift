import XCTest
@testable import EditorCore

final class EasingTests: XCTestCase {
    private func curve(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double) -> Easing {
        .cubicBezier(x1: x1, y1: y1, x2: x2, y2: y2)
    }

    /// The CSS curves, against values solved to full precision elsewhere (by bisection on the exact polynomial).
    func testCSSCurvesKnownValues() {
        let xs = [0.1, 0.25, 0.5, 0.75, 0.9]
        let known: [(Easing, [Double])] = [
            (curve(0.25, 0.1, 0.25, 1), [0.0947963057, 0.4085105914, 0.8024033876, 0.9604589783, 0.9943164775]),
            (.easeIn, [0.0170266097, 0.0934646507, 0.3153568126, 0.6218618692, 0.8394278458]),
            (.easeOut, [0.1605721542, 0.3781381308, 0.6846431874, 0.9065353493, 0.9829733903]),
            (curve(0.42, 0, 0.58, 1), [0.0197224535, 0.129161931, 0.5, 0.870838069, 0.9802775465]),
            (curve(0.5, -0.6, 0.5, 1.6), [-0.0878318509, -0.0670364053, 0.5, 1.0670364053, 1.0878318509]),
        ]
        for (easing, values) in known {
            for (x, y) in zip(xs, values) {
                XCTAssertEqual(easing.progress(x), y, accuracy: 1e-9, "\(easing) at \(x)")
            }
        }
    }

    func testEndpoints() {
        let all = Easing.presets + [curve(0.25, 0.1, 0.25, 1), curve(0.9, -1, 0.1, 2), curve(1, 0, 0, 1),
                                    curve(0, 0, 0, 0), curve(1, 1, 1, 1)]
        for easing in all {
            XCTAssertEqual(easing.progress(0), 0, "\(easing)")
            XCTAssertEqual(easing.progress(1), 1, "\(easing)")
            XCTAssertEqual(easing.progress(-0.5), 0, "\(easing)")
            XCTAssertEqual(easing.progress(1.5), 1, "\(easing)")
            if easing != .hold {
                XCTAssertEqual(easing.progress(1e-9), 0, accuracy: 1e-6, "\(easing)")
                XCTAssertEqual(easing.progress(1 - 1e-9), 1, accuracy: 1e-6, "\(easing)")
            }
        }
    }

    /// x only grows with the curve's parameter while the handles' x stay inside 0…1, and the solver finds it
    /// exactly, even where x is flat (handles at the corners).
    func testMonotonicXAndAccurateSolve() {
        var dice = RandomEditTests.Dice(state: 7)
        var curves = [EasingControlPoints(x1: 1, y1: 0, x2: 0, y2: 1), EasingControlPoints(x1: 0, y1: 0, x2: 0, y2: 1),
                      EasingControlPoints(x1: 1, y1: 0, x2: 1, y2: 1), EasingControlPoints(x1: 0.5, y1: 2, x2: 0.5, y2: -1)]
        for _ in 0..<200 {
            curves.append(EasingControlPoints(x1: .random(in: 0...1, using: &dice), y1: .random(in: -1...2, using: &dice),
                                              x2: .random(in: 0...1, using: &dice), y2: .random(in: -1...2, using: &dice)))
        }
        for p in curves {
            let bezier = UnitBezier(p)
            var last = -Double.infinity
            for i in 0...1000 {
                let t = Double(i) / 1000
                XCTAssertGreaterThanOrEqual(bezier.x(t), last - 1e-12, "\(p)")
                last = bezier.x(t)
            }
            var lastT = -Double.infinity
            for i in 1..<200 {
                let x = Double(i) / 200
                let t = bezier.t(atX: x)
                XCTAssertEqual(bezier.x(t), x, accuracy: 1e-10, "\(p) at \(x)")
                XCTAssertGreaterThanOrEqual(t, lastT - 1e-9, "\(p) at \(x)")
                lastT = t
            }
        }
    }

    /// The area under a curve (used for speed ramps) against a fine sum of its values, and the named speed shapes
    /// against their closed forms.
    func testAreaUnderTheCurve() {
        for p in [EasingControlPoints(x1: 0.25, y1: 0.1, x2: 0.25, y2: 1), EasingControlPoints(x1: 0.9, y1: 0, x2: 0.1, y2: 1),
                  EasingControlPoints(x1: 0, y1: 1, x2: 1, y2: 0), EasingControlPoints(x1: 0.4, y1: -1, x2: 0.6, y2: 2)] {
            let bezier = UnitBezier(p)
            var sum = 0.0
            let n = 200_000
            for i in 0..<n {
                let x = (Double(i) + 0.5) / Double(n)
                sum += bezier.y(atX: x) / Double(n)
                if (i + 1) % 50_000 == 0 {
                    XCTAssertEqual(bezier.area(toX: Double(i + 1) / Double(n)), sum, accuracy: 1e-8, "\(p)")
                }
            }
        }
        // The custom curve with the handles of a named shape gives that shape's area.
        let smooth = Easing.cubicBezier(x1: 1.0 / 3, y1: 0, x2: 2.0 / 3, y2: 1)
        for u in [0.0, 0.2, 0.5, 0.8, 1] {
            XCTAssertEqual(smooth.rampArea(u), Easing.easeInOut.rampArea(u), accuracy: 1e-12)
            XCTAssertEqual(smooth.rampShape(u), Easing.easeInOut.rampShape(u), accuracy: 1e-12)
            XCTAssertEqual(Easing.easeIn.rampArea(u), u * u * u / 3, accuracy: 1e-12)
            XCTAssertEqual(Easing.easeOut.rampArea(u), u * u - u * u * u / 3, accuracy: 1e-12)
        }
        // For speed a custom curve doesn't overshoot.
        let bounce = Easing.cubicBezier(x1: 0.5, y1: -1, x2: 0.5, y2: 2)
        for i in 0...100 { XCTAssertTrue((0...1).contains(bounce.rampShape(Double(i) / 100))) }
    }

    /// Fast enough for every frame of every keyframed number: well under a microsecond each.
    func testSolveIsFast() {
        let easing = curve(0.25, 0.1, 0.25, 1)
        let start = Date()
        var sum = 0.0
        for i in 0..<200_000 { sum += easing.progress(Double(i % 1000) / 1000) }
        XCTAssertGreaterThan(sum, 0)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    func testOldEaseInOutIsUnchanged() {
        for i in 0...100 {
            let x = Double(i) / 100
            XCTAssertEqual(Easing.easeInOut.progress(x), x * x * (3 - 2 * x), accuracy: 1e-12)
            // Smoothstep is exactly the curve with its handles.
            let p = Easing.easeInOut.controlPoints!
            XCTAssertEqual(curve(p.x1, p.y1, p.x2, p.y2).progress(x), x * x * (3 - 2 * x), accuracy: 1e-9)
        }
        XCTAssertEqual(curve(0, 0, 1, 1).progress(0.3), 0.3, accuracy: 1e-12)
        XCTAssertEqual(Easing.linear.progress(0.3), 0.3)
        XCTAssertEqual(Easing.hold.progress(0.99), 0)
    }

    func testNamesHandlesAndBack() {
        XCTAssertEqual(Easing.presets, [.linear, .hold, .easeIn, .easeOut, .easeInOut])
        XCTAssertEqual(Easing.allCases, Easing.presets)
        XCTAssertEqual(Easing.presets.map(\.title), ["Linear", "Hold", "Ease in", "Ease out", "Ease in and out"])
        XCTAssertEqual(curve(0.1, 0.2, 0.3, 0.4).title, "Custom")
        XCTAssertTrue(curve(0.1, 0.2, 0.3, 0.4).isCustom)
        XCTAssertFalse(Easing.presets.contains { $0.isCustom })
        XCTAssertNil(Easing.hold.controlPoints)
        for easing in Easing.presets where easing != .hold {
            XCTAssertEqual(Easing(controlPoints: easing.controlPoints!), easing)
        }
        XCTAssertEqual(Easing(controlPoints: EasingControlPoints(x1: 0.42, y1: 0, x2: 1, y2: 1)), .easeIn)
        XCTAssertEqual(Easing(controlPoints: EasingControlPoints(x1: 0.2, y1: 0.9, x2: 0.3, y2: 1)),
                       curve(0.2, 0.9, 0.3, 1))
        // Handles kept in range: x 0…1, y −1…2; not a number goes to linear's handle.
        XCTAssertEqual(Easing(controlPoints: EasingControlPoints(x1: -1, y1: 5, x2: 3, y2: -4)), curve(0, 2, 1, -1))
        XCTAssertEqual(curve(.nan, .infinity, 0.5, .nan).normalized, curve(0, 0, 0.5, 1))
        XCTAssertEqual(Keyframe(time: .zero, value: 1, easing: curve(2, 0, 0.5, 1)).easing, curve(1, 0, 0.5, 1))
    }

    func testCodingKeepsOldFilesAndRoundTrips() throws {
        // Old files: plain names.
        for (raw, easing) in [("linear", Easing.linear), ("hold", .hold), ("easeInOut", .easeInOut),
                              ("easeIn", .easeIn), ("easeOut", .easeOut)] {
            let json = #"{"time":0,"value":1,"easing":"\#(raw)"}"#
            XCTAssertEqual(try JSONDecoder().decode(Keyframe.self, from: Data(json.utf8)).easing, easing)
            // Named ones are still saved as their names, so older versions read them.
            let saved = String(decoding: try JSONEncoder().encode(Keyframe(time: .zero, value: 1, easing: easing)),
                               as: UTF8.self)
            XCTAssertTrue(saved.contains(#""easing":"\#(raw)""#), saved)
        }
        // A name from a newer version opens as linear.
        let newer = try JSONDecoder().decode(Keyframe.self, from: Data(#"{"time":0,"value":1,"easing":"spring"}"#.utf8))
        XCTAssertEqual(newer.easing, .linear)
        // Custom curves round-trip, and are kept in range when read.
        let custom = Keyframe(time: s(1), value: 2, easing: curve(0.1, -0.5, 0.9, 1.7))
        XCTAssertEqual(try JSONDecoder().decode(Keyframe.self, from: JSONEncoder().encode(custom)), custom)
        let wild = #"{"time":0,"value":1,"easing":{"cubicBezier":{"x1":-2,"y1":9,"x2":0.5,"y2":1}}}"#
        XCTAssertEqual(try JSONDecoder().decode(Keyframe.self, from: Data(wild.utf8)).easing, curve(0, 2, 0.5, 1))
    }

    func testOvershootStaysInRange() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        let bounce = curve(0.5, -1, 0.5, 2)
        try p.setKeyframe(.opacity, of: clip.id, at: s(1), value: 0, easing: bounce)
        try p.setKeyframe(.opacity, of: clip.id, at: s(3), value: 1)
        try p.setKeyframe(.volume, of: clip.id, at: s(1), value: 0, easing: bounce)
        try p.setKeyframe(.volume, of: clip.id, at: s(3), value: 4)
        let c = p.clip(clip.id)!
        for i in 0...200 {
            let t = s(Double(i) / 50)
            XCTAssertTrue((0...1).contains(c.opacity(at: t)))
            XCTAssertTrue((0...4).contains(c.volume(at: t)))
        }
        // It does overshoot: the curve dips under the start and runs past the end.
        XCTAssertEqual(c.opacity(at: s(1.3)), 0)
        XCTAssertEqual(c.opacity(at: s(2.7)), 1)
        // A position can overshoot inside its own range.
        try p.setKeyframe(.x, of: clip.id, at: s(1), value: 0, easing: bounce)
        try p.setKeyframe(.x, of: clip.id, at: s(3), value: 1)
        XCTAssertGreaterThan(p.clip(clip.id)!.value(of: .x, at: s(2.7)), 1)
        XCTAssertEqual(p.problems(), [])
    }

    // MARK: Edits

    func testSetKeyframeEasingKeepsTheValue() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        try p.setKeyframe(.x, of: clip.id, at: s(1), value: 0.25)
        try p.setKeyframe(.x, of: clip.id, at: s(3), value: 0.75)
        try p.setKeyframeEasing(.easeOut, .x, of: clip.id, at: s(1))
        var keys = p.clip(clip.id)!.keyframes.x
        XCTAssertEqual(keys.map(\.value), [0.25, 0.75])
        XCTAssertEqual(keys.map(\.easing), [.easeOut, .linear])
        XCTAssertEqual(p.clip(clip.id)!.value(of: .x, at: s(2)), 0.25 + 0.5 * Easing.easeOut.progress(0.5),
                       accuracy: 1e-9)
        // A custom one is kept in range; no keyframe at that time changes nothing.
        try p.setKeyframeEasing(curve(3, 0, 0.5, 9), .x, of: clip.id, at: s(3))
        keys = p.clip(clip.id)!.keyframes.x
        XCTAssertEqual(keys[1].easing, curve(1, 0, 0.5, 2))
        let before = p
        try p.setKeyframeEasing(.hold, .x, of: clip.id, at: s(2))
        XCTAssertEqual(p, before)
        // Within half a frame counts as the keyframe.
        try p.setKeyframeEasing(.hold, .x, of: clip.id, at: s(1) + Time(flicks: p.frame.flicks / 3))
        XCTAssertEqual(p.clip(clip.id)!.keyframes.x[0].easing, .hold)
        XCTAssertEqual(p.problems(), [])
    }

    func testSetMaskKeyframeEasingKeepsTheValue() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        let mask = try p.addMask(.ellipse, to: clip.id)
        try p.setMaskKeyframe(.width, of: mask.id, in: clip.id, at: s(1), value: 0.2)
        try p.setMaskKeyframe(.width, of: mask.id, in: clip.id, at: s(2), value: 0.8)
        let custom = curve(0.3, 0.1, 0.2, 1)
        try p.setMaskKeyframeEasing(custom, .width, of: mask.id, in: clip.id, at: s(1))
        let m = p.clip(clip.id)!.masks[0]
        XCTAssertEqual(m.width.keyframes.map(\.value), [0.2, 0.8])
        XCTAssertEqual(m.width.keyframes[0].easing, custom)
        XCTAssertEqual(m.value(.width, at: s(1.5)), 0.2 + 0.6 * custom.progress(0.5), accuracy: 1e-9)
        XCTAssertThrowsError(try p.setMaskKeyframeEasing(.hold, .width, of: UUID(), in: clip.id, at: s(1)))
        XCTAssertEqual(p.problems(), [])
    }

    func testEffectAndAudioEffectEasingUseTheCurve() throws {
        var (p, video, audio, _, v1, a1) = makeProject()
        let clip = try p.append(media: video, toTrack: v1, linkSound: false)
        let effect = try p.addEffect(.gaussianBlur, to: clip.id)
        try p.setKeyframing(true, parameter: "radius", of: effect.id, in: clip.id, at: s(1))
        try p.setEffectParameter("radius", of: effect.id, in: clip.id, to: 0, at: s(1))
        try p.setEffectParameter("radius", of: effect.id, in: clip.id, to: 100, at: s(2))
        try p.setEffectKeyframeEasing(.easeIn, parameter: "radius", of: effect.id, in: clip.id, at: s(1))
        let e = p.clip(clip.id)!.effects[0]
        XCTAssertEqual(e.value("radius", at: s(1.5)), 100 * Easing.easeIn.progress(0.5), accuracy: 1e-9)

        let song = try p.append(media: audio, toTrack: a1)
        let eq = try p.addAudioEffect(.equalizer, to: song.id)
        try p.setAudioEffectKeyframing(true, parameter: "mid", of: eq.id, in: song.id, at: s(1))
        try p.setAudioEffectParameter("mid", of: eq.id, in: song.id, to: -12, at: s(1))
        try p.setAudioEffectParameter("mid", of: eq.id, in: song.id, to: 12, at: s(2))
        let bounce = curve(0.4, -1, 0.6, 2)
        try p.setAudioEffectKeyframeEasing(bounce, parameter: "mid", of: eq.id, in: song.id, at: s(1))
        let a = p.clip(song.id)!.audioEffects[0]
        XCTAssertEqual(a.parameters["mid"]!.keyframes[0].easing, bounce)
        // The curve runs past the next keyframe's value, and is kept inside the setting's range.
        XCTAssertGreaterThan(a.value("mid", at: s(1.9)), 12)
        try p.setAudioEffectParameter("mid", of: eq.id, in: song.id, to: 20, at: s(2))
        XCTAssertEqual(p.clip(song.id)!.audioEffects[0].value("mid", at: s(1.8)), 24)
        XCTAssertEqual(p.problems(), [])
    }

    func testCustomVolumeCurveIsSampledFinely() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        let custom = curve(0.7, 0, 0.3, 1)
        // A short stretch (a fifth of a second) still gets enough points.
        try p.setKeyframe(.volume, of: clip.id, at: s(1), value: 0, easing: custom)
        try p.setKeyframe(.volume, of: clip.id, at: s(1.2), value: 1, easing: .easeOut)
        try p.setKeyframe(.volume, of: clip.id, at: s(4), value: 0.5)
        let c = p.clip(clip.id)!
        let points = c.loudness()
        let short = points.filter { $0.time > s(1) && $0.time < s(1.2) }
        XCTAssertGreaterThanOrEqual(short.count, 30)
        let long = points.filter { $0.time > s(1.2) && $0.time < s(4) }
        XCTAssertGreaterThanOrEqual(long.count, 55)
        for point in points { XCTAssertEqual(point.gain, c.volume(at: point.time), accuracy: 1e-9) }
        // Joined by straight ramps, the points stay close to the curve everywhere.
        for (a, b) in zip(points, points.dropFirst()) where b.time > a.time {
            let mid = Time(flicks: (a.time.flicks + b.time.flicks) / 2)
            XCTAssertEqual((a.gain + b.gain) / 2, c.volume(at: mid), accuracy: 0.02)
        }
    }
}
