import XCTest
@testable import EditorCore

/// Random keyframe graph edits for the random-edit test (cases 72–75 of `RandomEditTests`).
enum KeyframeGraphEdits {
    static func randomProperty<R: RandomNumberGenerator>(_ clip: Clip, dice: inout R) -> KeyframedProperty {
        var options: [KeyframedProperty] = ClipProperty.allCases.map { .clip($0) }
        options += clip.effects.flatMap { e in e.kind.parameters.map { KeyframedProperty.effect(e.id, parameter: $0.key) } }
        options += clip.masks.map { .mask($0.id, MaskParameter.allCases.randomElement(using: &dice)!) }
        options += clip.audioEffects.flatMap { e in e.kind.parameters.map { KeyframedProperty.audioEffect(e.id, parameter: $0.key) } }
        if clip.color.lut != nil { options.append(.lutIntensity) }
        options.append(.effect(UUID(), parameter: "radius"))   // gone
        return options.randomElement(using: &dice)!
    }

    static func random<R: RandomNumberGenerator>(_ project: inout Project, case k: Int, clip: Clip?, time: Time,
                                                 dice: inout R) throws {
        // On a copy: a failed edit changes nothing, the keyframes made for it included.
        var p = project
        try edit(&p, case: k, clip: clip, time: time, dice: &dice)
        project = p
    }

    private static func edit<R: RandomNumberGenerator>(_ p: inout Project, case k: Int, clip: Clip?, time: Time,
                                                       dice: inout R) throws {
        guard let clip = clip.flatMap({ p.clip($0.id) }) else { return }
        let property = randomProperty(clip, dice: &dice)
        // Mostly a time inside the clip.
        let time = Int.random(in: 0..<4, using: &dice) == 0 ? time
            : clip.start + clip.duration.scaled(by: Double.random(in: 0...1, using: &dice))
        // Often some keyframes first (pasted, which works for any number), so there is a graph to edit.
        if Bool.random(using: &dice) {
            let target: KeyframedProperty = k == 75 && Bool.random(using: &dice) ? .clip(.x) : property
            let board = KeyframeClipboard(keyframes: (0..<Int.random(in: 2...4, using: &dice)).map { i in
                Keyframe(time: Time(seconds: Double(i) * Double.random(in: 0.2...1.5, using: &dice)),
                         value: Double.random(in: -1...3, using: &dice), easing: randomEasing(&dice))
            })
            try? p.pasteKeyframes(board, into: target, of: clip.id, at: time)
            if k == 75 { try? p.pasteKeyframes(board, into: .clip(.y), of: clip.id, at: time) }
        }
        var times = (try? p.keyframeTimes(property, of: clip.id)) ?? []
        if times.isEmpty || Int.random(in: 0..<4, using: &dice) == 0 { times.append(time) }
        let some = Array(times.shuffled(using: &dice).prefix(Int.random(in: 1...3, using: &dice)))
        switch k {
        case 72:
            // A keyframe to work on, then its interpolation.
            if Bool.random(using: &dice), case let .clip(c) = property {
                try p.setKeyframe(c, of: clip.id, at: time, value: Double.random(in: -2...5, using: &dice))
            }
            try p.setKeyframeInterpolation(KeyframeInterpolation.allCases.randomElement(using: &dice)!, property,
                                           of: clip.id, at: some)
        case 73:
            if Bool.random(using: &dice) {
                try p.setKeyframeHandle(property, of: clip.id, at: some[0],
                                        side: Bool.random(using: &dice) ? .incoming : .outgoing,
                                        toTime: time, value: Double.random(in: -50...50, using: &dice),
                                        breakHandles: Bool.random(using: &dice))
            } else {
                try p.setKeyframeHandle(property, of: clip.id, at: some[0],
                                        side: Bool.random(using: &dice) ? .incoming : .outgoing,
                                        speed: Int.random(in: 0..<8, using: &dice) == 0 ? .nan : Double.random(in: -20...20, using: &dice),
                                        influence: Double.random(in: -0.5...1.5, using: &dice))
            }
        case 74:
            if Bool.random(using: &dice) {
                try p.moveKeyframes(property, of: clip.id, at: some, by: Time(seconds: Double.random(in: -2...2, using: &dice)),
                                    valueBy: Bool.random(using: &dice) ? 0 : Double.random(in: -1...1, using: &dice))
            } else {
                let board = try p.copyKeyframes(property, of: clip.id, at: some)
                let target = Bool.random(using: &dice) ? property : randomProperty(clip, dice: &dice)
                try p.pasteKeyframes(board, into: target, of: clip.id, at: time)
            }
        default:
            switch Int.random(in: 0..<5, using: &dice) {
            case 0: try p.setMotionPath(Int.random(in: 0..<4, using: &dice) > 0, of: clip.id)
            case 1: try p.setSpatialInterpolation(SpatialInterpolation.allCases.randomElement(using: &dice)!, of: clip.id, at: some)
            case 2:
                try p.setMotionPathTangent(of: clip.id, at: some[0], side: Bool.random(using: &dice) ? .incoming : .outgoing,
                                           to: PathPoint(x: Double.random(in: -1...1, using: &dice), y: Double.random(in: -1...1, using: &dice)),
                                           breakTangents: Bool.random(using: &dice))
            case 3: try p.setMotionPathRoving(Bool.random(using: &dice), of: clip.id, at: Bool.random(using: &dice) ? nil : some)
            default:
                try p.moveMotionPathPoint(of: clip.id, at: some[0], to: PathPoint(x: Double.random(in: -1...1, using: &dice),
                                                                                    y: Double.random(in: -1...1, using: &dice)))
            }
        }
    }
}

final class KeyframeGraphTests: XCTestCase {
    private func key(_ seconds: Double, _ value: Double, _ easing: Easing = .linear,
                     _ temporal: KeyframeTemporal? = nil) -> Keyframe {
        Keyframe(time: s(seconds), value: value, easing: easing, temporal: temporal)
    }

    private func bezier(inSpeed: Double = 0, inInfluence: Double = 1.0 / 3, outSpeed: Double = 0,
                        outInfluence: Double = 1.0 / 3, mode: HandleMode = .broken) -> KeyframeTemporal {
        KeyframeTemporal(incoming: .bezier, outgoing: .bezier, mode: mode,
                         inHandle: TemporalHandle(speed: inSpeed, influence: inInfluence),
                         outHandle: TemporalHandle(speed: outSpeed, influence: outInfluence))
    }

    /// The value of a cubic Bézier in (time, value) at a time, found by bisection on its exact polynomial.
    private func reference(_ p0: (Double, Double), _ p1: (Double, Double), _ p2: (Double, Double), _ p3: (Double, Double),
                           at x: Double) -> Double {
        func b(_ a: Double, _ b: Double, _ c: Double, _ d: Double, _ t: Double) -> Double {
            let u = 1 - t
            return u * u * u * a + 3 * u * u * t * b + 3 * u * t * t * c + t * t * t * d
        }
        var lo = 0.0, hi = 1.0
        for _ in 0..<200 {
            let mid = (lo + hi) / 2
            if b(p0.0, p1.0, p2.0, p3.0, mid) < x { lo = mid } else { hi = mid }
        }
        return b(p0.1, p1.1, p2.1, p3.1, (lo + hi) / 2)
    }

    // MARK: Temporal Bézier

    func testBezierSolvesKnownCurves() {
        // Speed 0 and a third's influence on both sides is smoothstep.
        let keys = [key(0, 0, .linear, bezier()), key(1, 1, .linear, bezier())]
        for x in stride(from: 0.0, through: 1.0, by: 0.05) {
            XCTAssertEqual(Keyframe.value(keys, at: s(x), fallback: 0), x * x * (3 - 2 * x), accuracy: 1e-9)
        }
        // An uneven one, with speed, over 2 seconds from 10 to 4: against bisection on the polynomial.
        let a = key(1, 10, .linear, bezier(outSpeed: 5, outInfluence: 0.8))
        let b = key(3, 4, .linear, bezier(inSpeed: -12, inInfluence: 0.1))
        let p0 = (1.0, 10.0), p1 = (1 + 0.8 * 2, 10 + 5 * 0.8 * 2), p2 = (3 - 0.1 * 2, 4 - (-12) * 0.1 * 2), p3 = (3.0, 4.0)
        for x in stride(from: 1.0, through: 3.0, by: 0.01) {
            XCTAssertEqual(Keyframe.value([a, b], at: s(x), fallback: 0), reference(p0, p1, p2, p3, at: x), accuracy: 1e-6, "\(x)")
        }
        // Its slope at the ends is the handles' speed.
        XCTAssertEqual(Keyframe.slope([a, b], at: s(1)), 5, accuracy: 1e-3)
        XCTAssertEqual(Keyframe.slope([a, b], at: s(3) - Time(flicks: 1)), -12, accuracy: 1e-2)
    }

    func testMonotonicInTimeAndContinuousAtKeyframes() {
        var dice = RandomEditTests.Dice(state: 11)
        for _ in 0..<200 {
            var keys: [Keyframe] = []
            var t = 0.0
            for _ in 0..<4 {
                let temporal = KeyframeTemporal(incoming: Bool.random(using: &dice) ? .bezier : .linear,
                                                outgoing: [.bezier, .linear, .hold].randomElement(using: &dice)!,
                                                inHandle: TemporalHandle(speed: .random(in: -10...10, using: &dice),
                                                                         influence: .random(in: 0...1, using: &dice)),
                                                outHandle: TemporalHandle(speed: .random(in: -10...10, using: &dice),
                                                                          influence: .random(in: 0...1, using: &dice)))
                keys.append(key(t, .random(in: -5...5, using: &dice), .linear, temporal))
                t += .random(in: 0.1...2, using: &dice)
            }
            // At each keyframe the value is the keyframe's (no jump in, and none out but for a hold's end).
            for (i, k) in keys.enumerated() {
                XCTAssertEqual(Keyframe.value(keys, at: k.time, fallback: 0), k.value, accuracy: 1e-9)
                if i > 0 {
                    let held = keys[i - 1].temporal!.outgoing == .hold
                    let before = Keyframe.value(keys, at: k.time - Time(flicks: 10), fallback: 0)
                    XCTAssertEqual(before, held ? keys[i - 1].value : k.value, accuracy: 1e-3)
                }
                if i + 1 < keys.count {
                    XCTAssertEqual(Keyframe.value(keys, at: k.time + Time(flicks: 10), fallback: 0), k.value, accuracy: 1e-3)
                }
            }
            // Never runs back in time: the stretch's parameter grows with time.
            for (a, b) in zip(keys, keys.dropFirst()) {
                let seg = CurveSegment(a, b)
                let curve = UnitBezier(EasingControlPoints(x1: seg.x1, y1: 0, x2: seg.x2, y2: 1))
                var last = -1.0
                for j in 0...200 {
                    let p = curve.t(atX: Double(j) / 200)
                    XCTAssertGreaterThanOrEqual(p, last - 1e-9)
                    last = p
                }
            }
        }
    }

    func testContinuousAndAutoAreSmoothThroughTheKeyframe() {
        var keys = [key(0, 0), key(1, 3), key(2.5, 4), key(4, 0)]
        keys = keys.withHandles()
        for i in keys.indices { keys.setInterpolation(.autoBezier, at: i) }
        keys.resolveHandles()
        for k in keys.dropFirst().dropLast() {
            let left = Keyframe.slope(keys, at: k.time - Time(flicks: 100))
            let right = Keyframe.slope(keys, at: k.time + Time(flicks: 100))
            XCTAssertEqual(left, right, accuracy: 1e-3)
        }
        // A peak is flat and never overshoots; rising stretches keep rising.
        XCTAssertEqual(keys[2].temporal!.inHandle.speed, 0)
        for i in 0...400 {
            let v = Keyframe.value(keys, at: s(Double(i) / 100), fallback: 0)
            XCTAssertLessThanOrEqual(v, 4 + 1e-9)
            XCTAssertGreaterThanOrEqual(v, -1e-9)
        }
        var last = -1.0
        for i in 0...250 {
            let v = Keyframe.value(keys, at: s(Double(i) / 100), fallback: 0)
            XCTAssertGreaterThanOrEqual(v, last - 1e-9)
            last = v
        }
        // Dragging an auto handle makes it continuous and turns the other one.
        keys.setHandle(.outgoing, at: 1, to: TemporalHandle(speed: 7, influence: 0.5), breaking: false)
        XCTAssertEqual(keys[1].temporal!.mode, .continuous)
        XCTAssertEqual(keys[1].temporal!.inHandle.speed, 7)
        // Broken: only the one.
        keys.setHandle(.outgoing, at: 1, to: TemporalHandle(speed: 1, influence: 0.5), breaking: true)
        XCTAssertEqual(keys[1].temporal!.mode, .broken)
        XCTAssertEqual(keys[1].temporal!.inHandle.speed, 7)
    }

    // MARK: Backward compatibility

    func testOldKeyframesKeepTheirCurveWithHandles() throws {
        // A file from before handles: plain keyframes, decoded as they were.
        let json = #"[{"time":0,"value":0,"easing":"easeIn"},{"time":1411200000,"value":2,"easing":{"cubicBezier":{"x1":0.3,"y1":-0.5,"x2":0.6,"y2":1.4}}},{"time":2822400000,"value":1,"easing":"hold"},{"time":3528000000,"value":5,"easing":"easeInOut"},{"time":4233600000,"value":-1,"easing":"linear"}]"#
        let old = try JSONDecoder().decode([Keyframe].self, from: Data(json.utf8))
        XCTAssertTrue(old.allSatisfy { $0.temporal == nil && $0.spatial == nil })
        // Saved again: the same JSON keys as before.
        let again = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as! [[String: Any]]
        XCTAssertTrue(again.allSatisfy { Set($0.keys) == ["time", "value", "easing"] })
        // Given handles, every curve stays exactly as it was.
        let handled = old.withHandles()
        XCTAssertTrue(handled.allSatisfy { $0.temporal != nil })
        for i in 0...700 {
            let t = s(Double(i) / 100)
            XCTAssertEqual(Keyframe.value(handled, at: t, fallback: 0), Keyframe.value(old, at: t, fallback: 0),
                           accuracy: 1e-9, "\(t.seconds)")
        }
        // And the easing kept for older versions comes back the same.
        var resolved = handled
        resolved.resolveHandles()
        XCTAssertEqual(resolved.map(\.easing).prefix(4), old.map(\.easing).prefix(4))
        XCTAssertEqual(handled[0].temporal!.interpolation, .easeOut)   // CSS ease-in leaves its keyframe slowly
        XCTAssertEqual(handled[2].temporal!.interpolation, .hold)
    }

    func testNewKeyframesSaveAndOpenTolerantly() throws {
        var keys = [key(0, 0), key(1, 1), key(2, 0)].withHandles()
        keys.setInterpolation(.easyEase, at: 0)
        keys.setInterpolation(.easyEase, at: 1)
        keys.setInterpolation(.autoBezier, at: 2)
        keys.resolveHandles()
        let data = try JSONEncoder().encode(keys)
        XCTAssertEqual(try JSONDecoder().decode([Keyframe].self, from: data), keys)
        // Kinds from a newer version and a missing handle open as something sensible.
        let wild = #"{"time":0,"value":1,"easing":"linear","temporal":{"incoming":"wobble","outgoing":"hold","mode":"magic","outHandle":{"speed":3,"influence":7}},"spatial":{"interpolation":"spiral","outX":0.2,"roving":true}}"#
        let k = try JSONDecoder().decode(Keyframe.self, from: Data(wild.utf8))
        XCTAssertEqual(k.temporal, KeyframeTemporal(incoming: .linear, outgoing: .hold, mode: .broken,
                                                    inHandle: TemporalHandle(speed: 0), outHandle: TemporalHandle(speed: 3, influence: 1)))
        XCTAssertEqual(k.spatial?.interpolation, .autoBezier)
        XCTAssertEqual(k.spatial?.outX, 0.2)
        // A clip's keyframes from before motion paths.
        let clipKeys = try JSONDecoder().decode(ClipKeyframes.self, from: Data(#"{"x":[],"opacity":[]}"#.utf8))
        XCTAssertNil(clipKeys.motionPath)
        // The easing kept beside the handles: Easy Ease both sides is the old ease in and out.
        XCTAssertEqual(keys[0].easing, .easeInOut)
    }

    // MARK: Graph and edits

    func testGraphSamplesAndHandlesInGraphSpace() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        try p.setKeyframe(.opacity, of: clip.id, at: s(1), value: 0)
        try p.setKeyframe(.opacity, of: clip.id, at: s(3), value: 1)
        try p.setKeyframeInterpolation(.easyEase, .clip(.opacity), of: clip.id, at: [s(1), s(3)])
        let g = try p.graphSamples(property: .clip(.opacity), clip: clip.id, range: TimeRange(start: .zero, end: s(4)), count: 41)
        XCTAssertEqual(g.keyframes.map(\.time), [s(1), s(3)])
        XCTAssertEqual(g.keyframes.map(\.interpolation), [.easyEase, .easyEase])
        XCTAssertEqual(g.samples.first { $0.time == s(2) }!.value, 0.5, accuracy: 1e-9)
        XCTAssertEqual(g.samples.first { $0.time == s(2) }!.speed, 0.75, accuracy: 1e-6)   // smoothstep's 1.5 over 2 s
        XCTAssertEqual(g.samples.first { $0.time == s(1) }!.speed, 0, accuracy: 1e-6)
        XCTAssertNil(g.keyframes[0].inHandle)   // nothing before it
        let out = try XCTUnwrap(g.keyframes[0].outHandle)
        XCTAssertEqual(out.time.seconds, 1 + 2.0 / 3, accuracy: 1e-6)
        XCTAssertEqual(out.value, 0, accuracy: 1e-9)

        // Drag the outgoing handle to (1.5 s, 0.4): influence 1/4, speed 0.8 per second.
        try p.setKeyframeHandle(.clip(.opacity), of: clip.id, at: s(1), side: .outgoing, toTime: s(1.5), value: 0.4)
        let g2 = try p.graphSamples(property: .clip(.opacity), clip: clip.id, range: TimeRange(start: .zero, end: s(4)), count: 5)
        let h = try XCTUnwrap(g2.keyframes[0].outHandle)
        XCTAssertEqual(h.time.seconds, 1.5, accuracy: 1e-6)
        XCTAssertEqual(h.value, 0.4, accuracy: 1e-9)
        XCTAssertEqual(h.influence, 0.25, accuracy: 1e-9)
        XCTAssertEqual(h.speed, 0.8, accuracy: 1e-9)
        XCTAssertEqual(Keyframe.slope(p.clip(clip.id)!.keyframes.opacity, at: s(1)), 0.8, accuracy: 1e-3)

        // On a clip at twice the speed the speed graph is per timeline second: twice as steep.
        _ = try p.setSpeed(clip.id, 2)
        let fast = try p.graphSamples(property: .clip(.opacity), clip: clip.id, range: TimeRange(start: .zero, end: s(2)), count: 9)
        XCTAssertEqual(fast.keyframes.map(\.time), [s(0.5), s(1.5)])
        XCTAssertEqual(fast.samples.first { $0.time == s(1) }!.speed,
                       2 * Keyframe.slope(p.clip(clip.id)!.keyframes.opacity, at: s(2)), accuracy: 1e-6)
        XCTAssertEqual(p.problems(), [])
    }

    func testInterpolationForSeveralAndHolds() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        for (t, v) in [(0.0, 1.0), (1.0, 3.0), (2.0, 2.0), (3.0, 4.0)] { try p.setKeyframe(.scale, of: clip.id, at: s(t), value: v) }
        try p.setKeyframeInterpolation(.hold, .clip(.scale), of: clip.id, at: [s(1), s(2)])
        let c = p.clip(clip.id)!
        XCTAssertEqual(c.value(of: .scale, at: s(1.5)), 3)
        XCTAssertEqual(c.value(of: .scale, at: s(2.9)), 2)
        XCTAssertEqual(c.value(of: .scale, at: s(0.5)), 2, accuracy: 1e-9)   // linear still
        XCTAssertEqual(c.keyframes.scale.map(\.easing), [.linear, .hold, .hold, .linear])
        // The graph draws the jump upright: a sample just before it holds the old value.
        let g = try p.graphSamples(property: .clip(.scale), clip: clip.id, range: TimeRange(start: .zero, end: s(3)), count: 4)
        XCTAssertTrue(g.samples.contains { $0.time == s(2) - Time(flicks: 1) && $0.value == 3 })
        // Linear again for all.
        try p.setKeyframeInterpolation(.linear, .clip(.scale), of: clip.id, at: try p.keyframeTimes(.clip(.scale), of: clip.id))
        XCTAssertEqual(p.clip(clip.id)!.value(of: .scale, at: s(1.5)), 2.5, accuracy: 1e-9)
        // The old easing edit still works on keyframes with handles.
        try p.setKeyframeEasing(.easeInOut, .scale, of: clip.id, at: s(0))
        XCTAssertEqual(p.clip(clip.id)!.value(of: .scale, at: s(0.25)), 1 + 2 * 0.15625, accuracy: 1e-9)
        XCTAssertEqual(p.problems(), [])
    }

    func testMoveCopyPasteAndUndo() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        let effect = try p.addEffect(.gaussianBlur, to: clip.id)
        let blur = KeyframedProperty.effect(effect.id, parameter: "radius")
        try p.setKeyframing(true, parameter: "radius", of: effect.id, in: clip.id, at: s(1))
        try p.setEffectParameter("radius", of: effect.id, in: clip.id, to: 50, at: s(2))
        try p.setEffectParameter("radius", of: effect.id, in: clip.id, to: 20, at: s(3))
        try p.setKeyframeInterpolation(.autoBezier, blur, of: clip.id, at: [s(2)])
        var h = History(p)
        // Move the middle one later and up.
        let moved = try h.perform("Move keyframes") { try $0.moveKeyframes(blur, of: clip.id, at: [s(2)], by: s(0.5), valueBy: 10) }
        _ = moved
        var keys = h.project.clip(clip.id)!.effects[0].parameters["radius"]!.keyframes
        XCTAssertEqual(keys.map(\.time), [s(1), s(2.5), s(3)])
        XCTAssertEqual(keys[1].value, 60)
        // Can't pass or land on another.
        XCTAssertThrowsError(try h.perform("x") { try $0.moveKeyframes(blur, of: clip.id, at: [s(2.5)], by: s(1)) })
        XCTAssertThrowsError(try h.perform("x") { try $0.moveKeyframes(blur, of: clip.id, at: [s(2.5)], by: s(-1.5)) })
        // Out of range values are kept inside.
        try h.perform("Move keyframes") { try $0.moveKeyframes(blur, of: clip.id, at: [s(2.5)], by: .zero, valueBy: 500) }
        XCTAssertEqual(h.project.clip(clip.id)!.effects[0].parameters["radius"]!.keyframes[1].value, 100)
        _ = h.undo()
        XCTAssertEqual(h.project.clip(clip.id)!.effects[0].parameters["radius"]!.keyframes[1].value, 60)
        _ = h.undo()
        XCTAssertEqual(h.project, p)

        // Copy two, paste them later on the clip's opacity: same spacing, values kept in range, handles kept.
        let board = try p.copyKeyframes(blur, of: clip.id, at: [s(2), s(3)])
        XCTAssertEqual(board.keyframes.map(\.time), [.zero, s(1)])
        let pasted = try p.pasteKeyframes(board, into: .clip(.opacity), of: clip.id, at: s(5))
        XCTAssertEqual(pasted, [s(5), s(6)])
        keys = p.clip(clip.id)!.keyframes.opacity
        XCTAssertEqual(keys.map(\.time), [s(5), s(6)])
        XCTAssertEqual(keys.map(\.value), [1, 1])
        XCTAssertNotNil(keys[0].temporal)
        // Pasting past the clip's end leaves those out.
        let late = try p.pasteKeyframes(board, into: blur, of: clip.id, at: s(9.5))
        XCTAssertEqual(late, [s(9.5)])
        XCTAssertThrowsError(try p.pasteKeyframes(KeyframeClipboard(keyframes: []), into: blur, of: clip.id, at: s(1)))
        // Select all.
        XCTAssertEqual(try p.keyframeTimes(blur, of: clip.id), [s(1), s(2), s(3), s(9.5)])
        XCTAssertEqual(p.problems(), [])
    }

    func testPictureSettingsRefusedOnSound() throws {
        var (p, _, audio, _, _, a1) = makeProject()
        let clip = try p.append(media: audio, toTrack: a1)
        let board = KeyframeClipboard(keyframes: [key(0, 1)])
        XCTAssertThrowsError(try p.pasteKeyframes(board, into: .clip(.scale), of: clip.id, at: s(1)))
        XCTAssertNoThrow(try p.pasteKeyframes(board, into: .clip(.volume), of: clip.id, at: s(1)))
        p.tracks[1].locked = true
        XCTAssertThrowsError(try p.setKeyframeInterpolation(.hold, .clip(.volume), of: clip.id, at: [s(1)])) {
            XCTAssertEqual($0 as? EditError, .trackLocked)
        }
    }

    // MARK: Motion path

    private func pathProject() throws -> (Project, UUID) {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        try p.setKeyframe(.x, of: clip.id, at: s(0), value: -0.3)
        try p.setKeyframe(.x, of: clip.id, at: s(1), value: 0)
        try p.setKeyframe(.x, of: clip.id, at: s(4), value: 0.3)
        try p.setKeyframe(.y, of: clip.id, at: s(0), value: 0)
        try p.setKeyframe(.y, of: clip.id, at: s(1), value: 0.3)
        try p.setKeyframe(.y, of: clip.id, at: s(4), value: 0)
        try p.setMotionPath(true, of: clip.id)
        return (p, clip.id)
    }

    func testOpacityKeysDoNotInheritMotionPathRoving() throws {
        var (p, id) = try pathProject()
        try p.setMotionPathRoving(true, of: id)
        for t in 0...4 {
            try p.setKeyframe(.opacity, of: id, at: Time(seconds: Double(t)), value: Double(t) / 4)
        }
        let graph = try p.graphSamples(property: .clip(.opacity), clip: id,
                                       range: TimeRange(start: .zero, end: s(4)), count: 9)
        XCTAssertEqual(graph.keyframes.count, 5)
        XCTAssertFalse(graph.keyframes.contains { $0.roving })
        XCTAssertFalse(graph.showsPathDistance)
    }

    func testMotionPathCurvesThroughThePoints() throws {
        var (p, id) = try pathProject()
        var c = p.clip(id)!
        XCTAssertTrue(c.keyframes.followsMotionPath)
        for (t, x, y) in [(0.0, -0.3, 0.0), (1.0, 0.0, 0.3), (4.0, 0.3, 0.0)] {
            XCTAssertEqual(c.value(of: .x, at: s(t)), x, accuracy: 1e-9)
            XCTAssertEqual(c.value(of: .y, at: s(t)), y, accuracy: 1e-9)
        }
        // Auto: smooth through the middle point (no corner), so it bulges above the straight line after it.
        let g = try XCTUnwrap(p.motionPath(of: id, count: 50))
        XCTAssertEqual(g.points.count, 3)
        XCTAssertEqual(g.points[1].interpolation, .autoBezier)
        let tin = g.points[1].inHandle - g.points[1].position, tout = g.points[1].outHandle - g.points[1].position
        XCTAssertEqual(tin.x * tout.y - tin.y * tout.x, 0, accuracy: 1e-12)   // in line
        let straight = 0.3 - (c.value(of: .x, at: s(2.5)) - 0) * 1   // y on the straight line from (0, 0.3) to (0.3, 0)
        XCTAssertGreaterThan(c.value(of: .y, at: s(2.5)), straight + 0.005)
        // Linear: straight lines.
        try p.setSpatialInterpolation(.linear, of: id, at: [s(1)])
        c = p.clip(id)!
        for t in stride(from: 1.0, through: 4.0, by: 0.25) {
            XCTAssertEqual(c.value(of: .y, at: s(t)), 0.3 - c.value(of: .x, at: s(t)), accuracy: 1e-9)
        }
        // Old versions see X and Y keyframes they can play.
        XCTAssertEqual(c.keyframes.x.count, 3); XCTAssertEqual(c.keyframes.y.count, 3)
        XCTAssertEqual(p.problems(), [])
    }

    func testMotionPathConstantSpeedWithRoving() throws {
        var (p, id) = try pathProject()
        // Without roving the speed jumps at the middle point (1 s for the first stretch, 3 s for the second).
        func speeds(_ c: Clip) -> [Double] {
            var out: [Double] = []
            var last = PathPoint(x: c.value(of: .x, at: .zero), y: c.value(of: .y, at: .zero))
            for i in 1...120 {
                let t = s(4 * Double(i) / 120)
                let pt = PathPoint(x: c.value(of: .x, at: t), y: c.value(of: .y, at: t))
                let dx = (pt.x - last.x) * 16 / 9, dy = pt.y - last.y
                out.append((dx * dx + dy * dy).squareRoot())
                last = pt
            }
            return out
        }
        let uneven = speeds(p.clip(id)!)
        XCTAssertGreaterThan(uneven.max()! / uneven.min()!, 2)
        try p.setMotionPathRoving(true, of: id)
        let c = p.clip(id)!
        XCTAssertNotEqual(c.keyframes.x[1].time, s(1))   // its time was worked out
        XCTAssertEqual(c.keyframes.x.map(\.time), c.keyframes.y.map(\.time))
        let even = speeds(c)
        let mean = even.reduce(0, +) / Double(even.count)
        for v in even { XCTAssertEqual(v, mean, accuracy: mean * 0.02) }
        XCTAssertTrue(try XCTUnwrap(p.motionPath(of: id)).constantSpeed)
        // The graph of Position X along a path is the distance travelled: a straight line now.
        let g = try p.graphSamples(property: .clip(.x), clip: id, range: TimeRange(start: .zero, end: s(4)), count: 9)
        XCTAssertTrue(g.showsPathDistance)
        for sample in g.samples where sample.time > .zero && sample.time < s(4) {
            XCTAssertEqual(sample.speed, g.samples[1].speed, accuracy: 1e-6)
        }
        XCTAssertEqual(p.problems(), [])
    }

    func testMotionPathEditsKeepXAndYTogether() throws {
        var (p, id) = try pathProject()
        // A keyframe set on X alone gets a Y one too; removing it takes both.
        try p.setKeyframe(.x, of: id, at: s(2), value: 0.1)
        XCTAssertEqual(p.clip(id)!.keyframes.y.map(\.time), [s(0), s(1), s(2), s(4)])
        try p.removeKeyframe(.y, of: id, at: s(2))
        XCTAssertEqual(p.clip(id)!.keyframes.x.map(\.time), [s(0), s(1), s(4)])
        // Moving a point's time moves both; easing the path's timing.
        try p.moveKeyframes(.clip(.x), of: id, at: [s(1)], by: s(1))
        XCTAssertEqual(p.clip(id)!.keyframes.y.map(\.time), [s(0), s(2), s(4)])
        XCTAssertThrowsError(try p.moveKeyframes(.clip(.x), of: id, at: [s(2)], by: .zero, valueBy: 1))
        try p.setKeyframeInterpolation(.easyEase, .clip(.x), of: id, at: [s(0), s(2), s(4)])
        let g = try p.graphSamples(property: .clip(.x), clip: id, range: TimeRange(start: .zero, end: s(4)), count: 3)
        XCTAssertEqual(g.samples.first!.speed, 0, accuracy: 1e-6)
        // Tangent drag on a continuous point turns the other.
        try p.setMotionPathTangent(of: id, at: s(2), side: .outgoing, to: PathPoint(x: 0.1, y: 0.3))
        let sp = p.clip(id)!.keyframes.x[1].spatial!
        XCTAssertEqual(sp.interpolation, .continuousBezier)
        XCTAssertEqual(sp.outX, 0.1, accuracy: 1e-12)
        XCTAssertEqual(sp.inY, 0, accuracy: 1e-12)
        XCTAssertLessThan(sp.inX, 0)
        try p.moveMotionPathPoint(of: id, at: s(2), to: PathPoint(x: 0.05, y: 0.4))
        XCTAssertEqual(p.clip(id)!.value(of: .y, at: s(2)), 0.4, accuracy: 1e-9)
        // Off: X and Y go back to animating on their own, with the timing's easing.
        try p.setMotionPath(false, of: id)
        let c = p.clip(id)!
        XCTAssertNil(c.keyframes.motionPath)
        XCTAssertTrue(c.keyframes.x.allSatisfy { $0.spatial == nil && $0.temporal == nil })
        XCTAssertEqual(c.keyframes.x.map(\.easing), c.keyframes.y.map(\.easing))
        XCTAssertEqual(p.problems(), [])
    }
}
