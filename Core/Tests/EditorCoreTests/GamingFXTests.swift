import XCTest
@testable import EditorCore

final class GamingEffectTests: XCTestCase {
    func testEveryNewEffectHasSoundDefaults() {
        XCTAssertFalse(EffectKind.allCases.contains(.unsupported))
        XCTAssertEqual(EffectKind.allCases.count, Set(EffectKind.allCases).count)
        for kind in EffectKind.gaming {
            XCTAssertTrue(EffectKind.allCases.contains(kind))
            XCTAssertNotNil(kind.gamingTitle, "\(kind)")
            XCTAssertFalse(kind.parameters.isEmpty, "\(kind)")
            XCTAssertEqual(Set(kind.parameters.map(\.key)).count, kind.parameters.count, "\(kind)")
            for p in kind.parameters {
                XCTAssertTrue(p.range.contains(p.defaultValue), "\(kind) \(p.key)")
                if let options = kind.options(p.key) {
                    XCTAssertEqual(Double(options.count - 1), p.range.upperBound, "\(kind) \(p.key)")
                    XCTAssertEqual(p.range.lowerBound, 0)
                }
            }
        }
        XCTAssertEqual(EffectKind.letterbox.parameter("ratio")?.defaultValue, 2.39)
        // Crop: four sides and a feather, none cutting anything by default, and offered between letterbox and
        // remove background.
        let crop = EffectKind.crop.parameters
        XCTAssertEqual(crop.map(\.key), ["left", "top", "right", "bottom", "feather"])
        XCTAssertTrue(crop.allSatisfy { $0.defaultValue == 0 })
        XCTAssertEqual(EffectKind.crop.title, "Crop")
        XCTAssertEqual(EffectKind.allCases.firstIndex(of: .crop), EffectKind.allCases.firstIndex(of: .letterbox)! + 1)
        XCTAssertEqual(EffectKind.unsupported.parameters, [])
    }

    func testNewEffectsAreAddedAnimatedAndSaved() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        for kind in EffectKind.gaming { try p.addEffect(kind, to: clip.id) }
        let shake = p.clip(clip.id)!.effects[0]
        XCTAssertEqual(shake.kind, .cameraShake)
        try p.setKeyframing(true, parameter: "amount", of: shake.id, in: clip.id, at: s(1))
        try p.setEffectParameter("amount", of: shake.id, in: clip.id, to: 500, at: s(2))
        XCTAssertEqual(p.clip(clip.id)!.effects[0].value("amount", at: s(2)), 200)
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(p)), p)
        XCTAssertThrowsError(try p.addEffect(.unsupported, to: clip.id))
    }

    func testAnEffectFromANewerVersionIsKeptAsSaved() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        try p.addEffect(.glow, to: clip.id)
        try p.addEffect(.sharpen, to: clip.id)
        var json = try JSONSerialization.jsonObject(with: ProjectFile.encode(p)) as! [String: Any]
        var tracks = json["tracks"] as! [[String: Any]]
        var clips = tracks[0]["clips"] as! [[String: Any]]
        var effects = clips[0]["effects"] as! [[String: Any]]
        effects[0]["kind"] = "laserBeam"
        effects[0]["parameters"] = ["power": ["value": 3, "keyframes": [] as [Any]]]
        clips[0]["effects"] = effects
        tracks[0]["clips"] = clips
        json["tracks"] = tracks
        let opened = try ProjectFile.decode(JSONSerialization.data(withJSONObject: json))
        let kept = opened.tracks[0].clips[0].effects
        XCTAssertEqual(kept.map(\.kind), [.unsupported, .sharpen])
        XCTAssertEqual(kept[0].savedKind, "laserBeam")
        XCTAssertEqual(kept[0].parameters["power"]?.value, 3)
        XCTAssertEqual(opened.problems(), [])
        // Saved again, it is as the newer version wrote it.
        let again = try JSONSerialization.jsonObject(with: ProjectFile.encode(opened)) as! [String: Any]
        let effect = (((again["tracks"] as! [[String: Any]])[0]["clips"] as! [[String: Any]])[0]["effects"] as! [[String: Any]])[0]
        XCTAssertEqual(effect["kind"] as? String, "laserBeam")
        XCTAssertNotNil((effect["parameters"] as? [String: Any])?["power"])
        // Its settings can't be changed here.
        XCTAssertThrowsError(try { var o = opened
            try o.setEffectParameter("power", of: kept[0].id, in: clip.id, to: 1, at: nil) }())
        // A kind alone decodes to the safe default.
        let kind = try JSONDecoder().decode([EffectKind].self, from: Data(#"["flash","fromTheFuture"]"#.utf8))
        XCTAssertEqual(kind, [.flash, .unsupported])
    }

    func testMovingEffectsAreTheSameForTheSameTime() {
        let a = EffectMotion.shake(at: s(1.234), amount: 30, frequency: 12, rotation: 2, seed: 7)
        let b = EffectMotion.shake(at: s(1.234), amount: 30, frequency: 12, rotation: 2, seed: 7)
        XCTAssertEqual(a.x, b.x); XCTAssertEqual(a.y, b.y); XCTAssertEqual(a.degrees, b.degrees)
        let other = EffectMotion.shake(at: s(1.234), amount: 30, frequency: 12, rotation: 2, seed: 8)
        XCTAssertNotEqual(a.x, other.x)
        var moved = false
        var last = EffectMotion.shake(at: .zero, amount: 30, frequency: 12, rotation: 2, seed: 1).x
        for i in 1...600 {
            let t = Time(seconds: Double(i) / 60)
            let v = EffectMotion.shake(at: t, amount: 30, frequency: 12, rotation: 2, seed: 1)
            XCTAssertLessThanOrEqual(abs(v.x), 30); XCTAssertLessThanOrEqual(abs(v.y), 30)
            XCTAssertLessThanOrEqual(abs(v.degrees), 2)
            // Smooth: no jump of more than half the amount between frames at 60 fps.
            XCTAssertLessThan(abs(v.x - last), 15)
            if abs(v.x) > 5 { moved = true }
            last = v.x
        }
        XCTAssertTrue(moved)
        XCTAssertEqual(EffectMotion.noise(3, 1), 0, accuracy: 1e-12)   // zero on whole numbers
        XCTAssertEqual(EffectMotion.glitchStep(at: s(0.51), rate: 10, seed: 1),
                       EffectMotion.glitchStep(at: s(0.59), rate: 10, seed: 1))
        XCTAssertNotEqual(EffectMotion.glitchStep(at: s(0.51), rate: 10, seed: 1),
                          EffectMotion.glitchStep(at: s(0.61), rate: 10, seed: 1))
    }

    func testPulses() {
        XCTAssertEqual(EffectMotion.pulse(at: s(3.3), rate: 0, decay: 8), 1)
        XCTAssertEqual(EffectMotion.pulse(at: s(0), rate: 2, decay: 8), 1, accuracy: 1e-9)
        XCTAssertEqual(EffectMotion.pulse(at: s(0.5), rate: 2, decay: 8), 1, accuracy: 1e-9)
        XCTAssertEqual(EffectMotion.pulse(at: s(0.25), rate: 2, decay: 8), exp(-2), accuracy: 1e-9)
        XCTAssertEqual(EffectMotion.pulse(at: s(-0.25), rate: 2, decay: 8), exp(-2), accuracy: 1e-9)
    }
}

final class GamingTransitionTests: XCTestCase {
    func testNamesDirectionsAndCurves() {
        XCTAssertEqual(TransitionKind.allCases.count, 24)
        for kind in TransitionKind.allCases {
            XCTAssertFalse(kind.title.isEmpty)
            XCTAssertNotEqual(kind.title, kind.rawValue, "\(kind)")
            XCTAssertTrue(TransitionKind.older.contains(kind.olderKind))
            XCTAssertGreaterThan(kind.suggestedDuration, .zero)
        }
        for kind in TransitionKind.older {
            XCTAssertEqual(kind.olderKind, kind)
            XCTAssertEqual(kind.defaultEasing, .linear)
        }
        XCTAssertEqual(TransitionKind.pushUp.direction, .up)
        XCTAssertEqual(TransitionKind.whipPanLeft.direction, .left)
        XCTAssertNil(TransitionKind.spin.direction)
        XCTAssertEqual(Transition(kind: .slideLeft).easing, .easeOut)
        XCTAssertEqual(Transition(kind: .slideLeft, easing: .linear).easing, .linear)
        XCTAssertEqual(TransitionKind.ease(0.5, .hold), 1)
        XCTAssertEqual(TransitionKind.ease(0.25, .easeInOut), 0.25 * 0.25 * (3 - 0.5), accuracy: 1e-6)
        // A bounce stops at the ends.
        let bounce = Easing(controlPoints: EasingControlPoints(x1: 0.3, y1: 2, x2: 0.7, y2: -1))
        for x in stride(from: 0.0, through: 1, by: 0.05) {
            XCTAssertTrue((0...1).contains(TransitionKind.ease(x, bounce)))
        }
    }

    func testSavedSoOlderVersionsStillOpenIt() throws {
        let encoder = JSONEncoder()
        func json(_ t: Transition) throws -> [String: Any] {
            try JSONSerialization.jsonObject(with: encoder.encode(t)) as! [String: Any]
        }
        // The older kinds are saved exactly as before.
        let old = try json(Transition(kind: .wipeLeft, duration: s(1)))
        XCTAssertEqual(Set(old.keys), ["kind", "duration"])
        XCTAssertEqual(old["kind"] as? String, "wipeLeft")
        // A new kind: one an older version knows, and the real one beside it.
        let whip = try json(Transition(kind: .whipPanRight, duration: s(0.4)))
        XCTAssertEqual(whip["kind"] as? String, "wipeRight")
        XCTAssertEqual(whip["style"] as? String, "whipPanRight")
        XCTAssertNil(whip["easing"])
        let eased = try json(Transition(kind: .crossDissolve, duration: s(1), easing: .easeIn))
        XCTAssertEqual(eased["easing"] as? String, "easeIn")
        for kind in TransitionKind.allCases {
            for easing in [nil, Easing.linear, .hold, .easeOut, .cubicBezier(x1: 0.2, y1: 1.5, x2: 0.5, y2: 1)] {
                let t = Transition(kind: kind, duration: s(0.7), easing: easing)
                XCTAssertEqual(try JSONDecoder().decode(Transition.self, from: encoder.encode(t)), t)
            }
        }
        // Names this version doesn't know.
        func decode(_ text: String) throws -> Transition { try JSONDecoder().decode(Transition.self, from: Data(text.utf8)) }
        let d = try encoder.encode(s(1)); let duration = String(decoding: d, as: UTF8.self)
        XCTAssertEqual(try decode(#"{"kind":"dipToWhite","style":"warpSpeed","duration":\#(duration)}"#).kind, .dipToWhite)
        XCTAssertEqual(try decode(#"{"kind":"morph","duration":\#(duration)}"#).kind, .crossDissolve)
        XCTAssertEqual(try decode(#"{"kind":"pushDown","duration":\#(duration)}"#).kind, .pushDown)
        XCTAssertEqual(try decode(#"{"kind":"crossDissolve","style":"spin","duration":\#(duration)}"#).easing, .easeInOut)
    }

    func testPlayedWithTheirCurve() throws {
        var (p, video, _, _, v1, _) = makeProject()
        _ = try p.append(media: video, toTrack: v1)
        let b = try p.append(media: video, toTrack: v1)
        try p.setTransition(b.id, Transition(kind: .whipPanLeft, duration: s(1),
                                             easing: .cubicBezier(x1: 3, y1: 0, x2: 0.5, y2: 1)))
        XCTAssertEqual(p.clip(b.id)!.transitionIn?.easing, .cubicBezier(x1: 1, y1: 0, x2: 0.5, y2: 1))
        let played = p.playedTransitions(trackIndex: 0)
        XCTAssertEqual(played.count, 1)
        XCTAssertEqual(played[0].kind, .whipPanLeft)
        let segments = RenderPlan.videoSegments(p)
        let during = segments.first { $0.layers.count == 2 }!
        let layer = during.layers[1].transition!
        XCTAssertEqual(layer.kind, .whipPanLeft)
        XCTAssertEqual(layer.role, .incoming)
        XCTAssertEqual(layer.easing, p.clip(b.id)!.transitionIn!.easing)
        let mid = layer.window.start + Time(flicks: layer.window.duration.flicks / 4)
        XCTAssertEqual(layer.easedProgress(at: mid), TransitionKind.ease(0.25, layer.easing), accuracy: 1e-9)
        XCTAssertEqual(played[0].easedProgress(at: mid), layer.easedProgress(at: mid))
        XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(p)), p)
        XCTAssertEqual(p.problems(), [])
    }
}

final class EffectPresetTests: XCTestCase {
    func testBuiltInPresets() throws {
        XCTAssertEqual(Set(EffectPreset.builtIn.map(\.id)).count, EffectPreset.builtIn.count)
        for name in ["Hit shake", "Glitch hit", "Velocity punch", "Cinematic bars"] {
            XCTAssertTrue(EffectPreset.builtIn.contains { $0.name == name }, name)
        }
        for preset in EffectPreset.builtIn {
            for item in preset.items {
                for key in Array(item.values.keys) + Array(item.keyframes.keys) {
                    XCTAssertNotNil(item.kind.parameter(key), "\(preset.id) \(item.kind) \(key)")
                }
            }
            var (p, video, _, _, v1, _) = makeProject()
            let clip = try p.append(media: video, toTrack: v1)
            let made = try p.applyEffectPreset(preset, to: clip.id, at: s(2))
            XCTAssertEqual(made.map(\.kind), preset.items.map(\.kind))
            XCTAssertEqual(p.problems(), [], preset.id)
            XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(p)), p)
        }
        XCTAssertEqual(EffectPreset.builtIn("hitShake")?.name, "Hit shake")
        XCTAssertTrue(EffectPreset.builtIn("hitShake")!.isTimed)
        XCTAssertFalse(EffectPreset.builtIn("cinematicBars")!.isTimed)
    }

    func testKeyframesStartWhereThePresetIsPut() throws {
        var (p, video, _, _, v1, _) = makeProject()
        _ = try p.append(media: video, toTrack: v1)
        let clip = try p.append(media: video, toTrack: v1)   // 10…20 s on the timeline
        try p.setSpeed(clip.id, 2)                           // now 10…15, source 0…10
        let shake = try p.applyEffectPreset(EffectPreset.builtIn("hitShake")!, to: clip.id, at: s(12.01))[0]
        let keys = shake.parameters["amount"]!.keyframes
        XCTAssertEqual(keys.map(\.value), [60, 0])
        // On the frame grid, in the media's own time (two seconds of source per timeline second).
        XCTAssertEqual(keys[0].time, p.clip(clip.id)!.sourceTime(at: p.settings.frameRate.snap(s(12.01))))
        XCTAssertEqual(keys[0].easing, .easeOut)
        XCTAssertEqual(shake.value("frequency", at: .zero), 18)
        XCTAssertEqual(shake.value("amount", at: keys[1].time + s(1)), 0)
        // Near the end: the keys stop at the clip's end.
        let late = try p.applyEffectPreset(EffectPreset.builtIn("velocityPunch")!, to: clip.id, at: s(14.9))
        for effect in late {
            let keys = effect.parameters["amount"]!.keyframes
            XCTAssertLessThanOrEqual(keys.last!.time, p.clip(clip.id)!.sourceTime(at: p.clip(clip.id)!.end))
        }
        // Outside the clip: from its nearest end.
        let early = try p.applyEffectPreset(EffectPreset.builtIn("hitShake")!, to: clip.id, at: s(1))[0]
        XCTAssertEqual(early.parameters["amount"]!.keyframes[0].time, p.clip(clip.id)!.sourceStart)
        XCTAssertEqual(p.clip(clip.id)!.effects.count, 4)
        XCTAssertEqual(p.problems(), [])
    }

    func testOneUndoStepAndRefusals() throws {
        var (p, video, audio, _, v1, a1) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        let sound = try p.append(media: audio, toTrack: a1)
        var h = History(p)
        try h.perform("Glitch hit") { _ = try $0.applyEffectPreset(EffectPreset.builtIn("glitchHit")!, to: clip.id, at: s(1)) }
        XCTAssertEqual(h.project.clip(clip.id)!.effects.count, 2)
        XCTAssertEqual(h.undoName, "Glitch hit")
        XCTAssertTrue(h.undo())
        XCTAssertEqual(h.project.clip(clip.id)!.effects, [])
        XCTAssertThrowsError(try p.applyEffectPreset(EffectPreset.builtIn("hitShake")!, to: sound.id, at: s(1)))
        XCTAssertThrowsError(try p.applyEffectPreset(EffectPreset(id: "x", name: "Empty", items: []), to: clip.id, at: s(1)))
        XCTAssertThrowsError(try p.applyEffectPreset(EffectPreset(id: "x", name: "Odd", items: [.init(.unsupported)]),
                                                     to: clip.id, at: s(1)))
        p.tracks[0].locked = true
        XCTAssertThrowsError(try p.applyEffectPreset(EffectPreset.builtIn("hitShake")!, to: clip.id, at: s(1)))
        // Values out of range are kept in it.
        p.tracks[0].locked = false
        let wild = EffectPreset(id: "w", name: "Wild", items: [.init(.rgbSplit, ["amount": 1e9, "angle": .nan])])
        let made = try p.applyEffectPreset(wild, to: clip.id, at: s(1))[0]
        XCTAssertEqual(made.value("amount", at: .zero), 100)
        XCTAssertEqual(made.value("angle", at: .zero), 0)
        XCTAssertEqual(p.problems(), [])
    }
}
