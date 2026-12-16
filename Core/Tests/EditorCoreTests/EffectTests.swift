import XCTest
@testable import EditorCore

final class AnimatableTests: XCTestCase {
    func testNoKeyframesIsTheValue() {
        let a = Animatable(value: 3)
        XCTAssertFalse(a.isAnimated)
        XCTAssertEqual(a.value(at: .zero), 3)
        XCTAssertEqual(a.value(at: s(-5)), 3)
    }

    func testEdgesAndOneKeyframe() {
        let one = Animatable(value: 3, keyframes: [Keyframe(time: s(1), value: 7)])
        XCTAssertEqual(one.value(at: .zero), 7)
        XCTAssertEqual(one.value(at: s(1)), 7)
        XCTAssertEqual(one.value(at: s(9)), 7)
        let two = Animatable(value: 0, keyframes: [Keyframe(time: s(1), value: 10), Keyframe(time: s(3), value: 20)])
        XCTAssertEqual(two.value(at: s(0.5)), 10)
        XCTAssertEqual(two.value(at: s(1)), 10)
        XCTAssertEqual(two.value(at: s(3)), 20)
        XCTAssertEqual(two.value(at: s(4)), 20)
    }

    func testEasings() {
        func curve(_ easing: Easing) -> Animatable {
            Animatable(value: 0, keyframes: [Keyframe(time: s(0), value: 0, easing: easing),
                                             Keyframe(time: s(4), value: 8, easing: .hold),
                                             Keyframe(time: s(6), value: 2)])
        }
        let linear = curve(.linear), hold = curve(.hold), ease = curve(.easeInOut)
        XCTAssertEqual(linear.value(at: s(1)), 2, accuracy: 1e-9)
        XCTAssertEqual(linear.value(at: s(2)), 4, accuracy: 1e-9)
        XCTAssertEqual(hold.value(at: s(1)), 0)
        XCTAssertEqual(hold.value(at: s(3.99)), 0)
        XCTAssertEqual(hold.value(at: s(4)), 8)
        // Smoothstep: slow at both ends, half way in the middle.
        XCTAssertEqual(ease.value(at: s(1)), 8 * (0.25 * 0.25 * (3 - 0.5)), accuracy: 1e-9)
        XCTAssertEqual(ease.value(at: s(2)), 4, accuracy: 1e-9)
        XCTAssertLessThan(ease.value(at: s(0.5)), linear.value(at: s(0.5)))
        XCTAssertGreaterThan(ease.value(at: s(3.5)), linear.value(at: s(3.5)))
        // The second keyframe holds until the third, whatever the first's easing.
        for a in [linear, hold, ease] {
            XCTAssertEqual(a.value(at: s(5)), 8)
            XCTAssertEqual(a.value(at: s(6)), 2)
        }
    }

    func testEffectDefaultsAndClamping() {
        for kind in EffectKind.allCases {
            let effect = Effect(kind: kind)
            XCTAssertTrue(effect.enabled)
            XCTAssertFalse(kind.title.isEmpty)
            XCTAssertEqual(Set(effect.parameters.keys), Set(kind.parameters.map(\.key)))
            for p in kind.parameters {
                XCTAssertTrue(p.range.contains(p.defaultValue), "\(kind) \(p.key)")
                XCTAssertEqual(effect.value(p.key, at: .zero), p.defaultValue)
            }
        }
        var blur = Effect(kind: .gaussianBlur)
        XCTAssertEqual(blur.value("nothing", at: .zero), 0)
        blur.parameters["radius"] = Animatable(value: 500)
        XCTAssertEqual(blur.value("radius", at: .zero), 100)
        blur.parameters["radius"] = nil
        XCTAssertEqual(blur.value("radius", at: .zero), 10)
        XCTAssertEqual(EffectKind.chromaKey.parameter("hue")?.defaultValue, 120)
        XCTAssertEqual(EffectKind.motionBlur.parameter("shutterAngle")?.range, 0...720)
    }
}

final class EffectTests: XCTestCase {
    func testRadiantGlowSettingsAndOlderFiles() throws {
        let kind = EffectKind.radiantGlow
        XCTAssertEqual(kind.title, "Radiant glow")
        XCTAssertTrue(EffectKind.allCases.contains(kind))
        // Offered with the other glows.
        XCTAssertEqual(EffectKind.allCases.firstIndex(of: kind), EffectKind.allCases.firstIndex(of: .glow).map { $0 + 1 })
        XCTAssertEqual(kind.parameters.map(\.key), ["radius", "exposure", "threshold", "smoothness", "falloff", "tintHue",
                                                   "tintAmount", "saturation", "chromatic", "luminanceOnly", "glowOnly",
                                                   "blend", "quality"])
        XCTAssertEqual(kind.parameter("radius")?.range, 1...1000)
        XCTAssertEqual(kind.parameter("quality")?.defaultValue, 9)
        XCTAssertEqual(kind.options("blend"), ["Add", "Screen"])
        XCTAssertEqual(kind.options("glowOnly"), ["Off", "On"])
        XCTAssertNil(kind.options("radius"))
        // Saved with only some settings (or by an older build of this effect): the rest open at their defaults.
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","kind":"radiantGlow","parameters":{"radius":{"value":400,"keyframes":[]}}}"#
        let e = try JSONDecoder().decode(Effect.self, from: Data(json.utf8))
        XCTAssertEqual(e.kind, .radiantGlow)
        XCTAssertEqual(e.value("radius", at: .zero), 400)
        XCTAssertEqual(e.value("threshold", at: .zero), 0.6)
        XCTAssertEqual(Set(e.parameters.keys), Set(kind.parameters.map(\.key)))
        // Out of range values are kept in range.
        var loud = Effect(kind: .radiantGlow)
        loud.parameters["exposure"] = Animatable(value: 9)
        XCTAssertEqual(loud.value("exposure", at: .zero), 4)
        // It round-trips.
        let back = try JSONDecoder().decode(Effect.self, from: JSONEncoder().encode(e))
        XCTAssertEqual(back, e)
    }

    func testOldFilesOpenWithoutEffects() throws {
        var (p, video, _, _, v1, _) = makeProject()
        try p.append(media: video, toTrack: v1)
        var json = try JSONSerialization.jsonObject(with: ProjectFile.encode(p)) as! [String: Any]
        var tracks = json["tracks"] as! [[String: Any]]
        var clips = tracks[0]["clips"] as! [[String: Any]]
        XCTAssertNotNil(clips[0]["effects"])
        for key in ["effects", "keyframes"] { clips[0][key] = nil }
        tracks[0]["clips"] = clips
        json["tracks"] = tracks
        let old = try ProjectFile.decode(JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(old, p)
        XCTAssertEqual(old.tracks[0].clips[0].effects, [])
        XCTAssertTrue(old.tracks[0].clips[0].keyframes.isEmpty)
    }

    func testEffectsAndKeyframesSurviveSaving() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        let blur = try p.addEffect(.gaussianBlur, to: clip.id)
        try p.addEffect(.chromaKey, to: clip.id)
        try p.setKeyframing(true, parameter: "radius", of: blur.id, in: clip.id, at: s(1))
        try p.setEffectParameter("radius", of: blur.id, in: clip.id, to: 50, at: s(3))
        try p.setKeyframe(.opacity, of: clip.id, at: s(2), value: 0.5, easing: .easeInOut)
        try p.setKeyframe(.x, of: clip.id, at: s(4), value: 0.3, easing: .hold)
        XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(p)), p)
        XCTAssertEqual(p.problems(), [])
    }

    func testEffectMissingOrExtraSettingsOpen() throws {
        let id = UUID()
        let json = """
        {"id":"\(id.uuidString)","kind":"vignette","parameters":{"intensity":{"value":1.5,"keyframes":[]},"old":{"value":1,"keyframes":[]}}}
        """
        let effect = try JSONDecoder().decode(Effect.self, from: Data(json.utf8))
        XCTAssertTrue(effect.enabled)
        XCTAssertEqual(Set(effect.parameters.keys), ["intensity", "radius"])
        XCTAssertEqual(effect.value("intensity", at: .zero), 1.5)
        XCTAssertEqual(effect.value("radius", at: .zero), 1)
        let keyframes = try JSONDecoder().decode(ClipKeyframes.self, from: Data(#"{"opacity":[{"time":0,"value":1,"easing":"hold"}]}"#.utf8))
        XCTAssertEqual(keyframes.opacity, [Keyframe(time: .zero, value: 1, easing: .hold)])
        XCTAssertEqual(keyframes.volume, [])
    }

    func testAddRemoveMoveEnable() throws {
        var (p, video, audio, _, v1, a1) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        let song = try p.append(media: audio, toTrack: a1)
        XCTAssertThrowsError(try p.addEffect(.glow, to: song.id)) { XCTAssertEqual($0 as? EditError, .wrongTrackKind) }
        XCTAssertThrowsError(try p.addEffect(.glow, to: UUID())) { XCTAssertEqual($0 as? EditError, .noSuchClip) }
        let a = try p.addEffect(.glow, to: clip.id)
        let b = try p.addEffect(.sharpen, to: clip.id)
        let c = try p.addEffect(.pixelate, to: clip.id)
        func order() -> [UUID] { p.clip(clip.id)!.effects.map(\.id) }
        XCTAssertEqual(order(), [a.id, b.id, c.id])
        try p.moveEffect(c.id, in: clip.id, to: 0)
        XCTAssertEqual(order(), [c.id, a.id, b.id])
        try p.moveEffect(c.id, in: clip.id, to: 99)
        XCTAssertEqual(order(), [a.id, b.id, c.id])
        try p.moveEffect(b.id, in: clip.id, to: -3)
        XCTAssertEqual(order(), [b.id, a.id, c.id])
        try p.setEffectEnabled(a.id, in: clip.id, false)
        XCTAssertFalse(p.clip(clip.id)!.effects[1].enabled)
        try p.removeEffect(b.id, from: clip.id)
        XCTAssertEqual(order(), [a.id, c.id])
        XCTAssertThrowsError(try p.removeEffect(b.id, from: clip.id)) { XCTAssertEqual($0 as? EditError, .noSuchEffect) }
        p.tracks[0].locked = true
        let before = p
        XCTAssertThrowsError(try p.addEffect(.glow, to: clip.id)) { XCTAssertEqual($0 as? EditError, .trackLocked) }
        XCTAssertThrowsError(try p.setEffectEnabled(a.id, in: clip.id, true)) { XCTAssertEqual($0 as? EditError, .trackLocked) }
        XCTAssertThrowsError(try p.setKeyframe(.opacity, of: clip.id, at: s(1), value: 0)) { XCTAssertEqual($0 as? EditError, .trackLocked) }
        XCTAssertEqual(p, before)
    }

    func testSetParameterWithoutKeyframes() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        let e = try p.addEffect(.directionalBlur, to: clip.id)
        try p.setEffectParameter("angle", of: e.id, in: clip.id, to: 45, at: nil)
        try p.setEffectParameter("radius", of: e.id, in: clip.id, to: 1000, at: s(3))   // no keyframes: time unused
        var effect = p.clip(clip.id)!.effects[0]
        XCTAssertEqual(effect.parameters["angle"], Animatable(value: 45))
        XCTAssertEqual(effect.parameters["radius"], Animatable(value: 200))
        try p.setEffectParameter("radius", of: e.id, in: clip.id, to: -5, at: nil)
        effect = p.clip(clip.id)!.effects[0]
        XCTAssertEqual(effect.value("radius", at: s(2)), 0)
        XCTAssertThrowsError(try p.setEffectParameter("radius", of: e.id, in: clip.id, to: .nan, at: nil)) {
            XCTAssertEqual($0 as? EditError, .outOfRange)
        }
        XCTAssertThrowsError(try p.setEffectParameter("radius", of: e.id, in: clip.id, to: .infinity, at: nil))
        XCTAssertThrowsError(try p.setEffectParameter("amount", of: e.id, in: clip.id, to: 1, at: nil)) {
            XCTAssertEqual($0 as? EditError, .outOfRange)
        }
        XCTAssertThrowsError(try p.setEffectParameter("radius", of: UUID(), in: clip.id, to: 1, at: nil)) {
            XCTAssertEqual($0 as? EditError, .noSuchEffect)
        }
        XCTAssertEqual(p.problems(), [])
    }

    func testKeyframingAnEffectSetting() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        let e = try p.addEffect(.gaussianBlur, to: clip.id)
        try p.setEffectParameter("radius", of: e.id, in: clip.id, to: 20, at: nil)
        // On: a first keyframe at the playhead, with the value it had.
        try p.setKeyframing(true, parameter: "radius", of: e.id, in: clip.id, at: s(1.01))
        var radius: Animatable { p.clip(clip.id)!.effects[0].parameters["radius"]! }
        XCTAssertEqual(radius.keyframes, [Keyframe(time: s(1), value: 20)])
        try p.setKeyframing(true, parameter: "radius", of: e.id, in: clip.id, at: s(5))   // already on: nothing
        XCTAssertEqual(radius.keyframes.count, 1)
        // With keyframes a time is needed, and it adds or replaces the keyframe there.
        XCTAssertThrowsError(try p.setEffectParameter("radius", of: e.id, in: clip.id, to: 5, at: nil)) {
            XCTAssertEqual($0 as? EditError, .outOfRange)
        }
        try p.setEffectParameter("radius", of: e.id, in: clip.id, to: 60, at: s(3))
        try p.setEffectParameter("radius", of: e.id, in: clip.id, to: 40, at: s(2))
        try p.setEffectParameter("radius", of: e.id, in: clip.id, to: 80, at: s(3) + Time(flicks: 1000))
        XCTAssertEqual(radius.keyframes.map(\.time), [s(1), s(2), s(3)])
        XCTAssertEqual(radius.keyframes.map(\.value), [20, 40, 80])
        XCTAssertEqual(p.clip(clip.id)!.effects[0].value("radius", at: s(2.5)), 60, accuracy: 1e-9)
        XCTAssertTrue(p.hasKeyframe(radius.keyframes, of: p.clip(clip.id)!, at: s(2)))
        XCTAssertFalse(p.hasKeyframe(radius.keyframes, of: p.clip(clip.id)!, at: s(2.5)))
        // Outside the clip: refused.
        XCTAssertThrowsError(try p.setEffectParameter("radius", of: e.id, in: clip.id, to: 1, at: s(11))) {
            XCTAssertEqual($0 as? EditError, .outOfRange)
        }
        try p.setEffectKeyframeEasing(.hold, parameter: "radius", of: e.id, in: clip.id, at: s(2))
        XCTAssertEqual(p.clip(clip.id)!.effects[0].value("radius", at: s(2.5)), 40)
        try p.removeEffectKeyframe(parameter: "radius", of: e.id, in: clip.id, at: s(2))
        XCTAssertEqual(radius.keyframes.map(\.time), [s(1), s(3)])
        // Off: keeps the value it has at that moment.
        try p.setKeyframing(false, parameter: "radius", of: e.id, in: clip.id, at: s(2))
        XCTAssertEqual(radius, Animatable(value: 50))
        // The last keyframe removed: the value stays.
        try p.setKeyframing(true, parameter: "radius", of: e.id, in: clip.id, at: s(4))
        try p.setEffectParameter("radius", of: e.id, in: clip.id, to: 70, at: s(4))
        try p.removeEffectKeyframe(parameter: "radius", of: e.id, in: clip.id, at: s(4))
        XCTAssertEqual(radius, Animatable(value: 70))
        XCTAssertEqual(p.problems(), [])
    }

    func testClipKeyframes() throws {
        var (p, video, audio, _, v1, a1) = makeProject()
        let clip = try p.append(media: video, toTrack: v1, linkSound: false)
        try p.adjust(clip.id) { $0.opacity = 0.8; $0.transform.scale = 2 }
        var c: Clip { p.clip(clip.id)! }
        XCTAssertEqual(c.opacity(at: s(3)), 0.8)
        XCTAssertEqual(c.transform(at: s(3)), ClipTransform(scale: 2))
        try p.setKeyframe(.opacity, of: clip.id, at: s(2), value: 0)
        try p.setKeyframe(.opacity, of: clip.id, at: s(4), value: 5)   // kept inside 0…1
        try p.setKeyframe(.x, of: clip.id, at: s(2), value: -1, easing: .easeInOut)
        try p.setKeyframe(.x, of: clip.id, at: s(4), value: 1)
        try p.setKeyframe(.rotation, of: clip.id, at: s(2), value: 90, easing: .hold)
        try p.setKeyframe(.rotation, of: clip.id, at: s(4), value: 180)
        try p.setKeyframe(.volume, of: clip.id, at: s(1), value: 0)
        try p.setKeyframe(.volume, of: clip.id, at: s(3), value: 2)
        XCTAssertEqual(c.opacity(at: s(1)), 0)
        XCTAssertEqual(c.opacity(at: s(3)), 0.5, accuracy: 1e-9)
        XCTAssertEqual(c.opacity(at: s(9)), 1)
        XCTAssertEqual(c.volume(at: s(2)), 1, accuracy: 1e-9)
        let t = c.transform(at: s(3))
        XCTAssertEqual(t.x, 0, accuracy: 1e-9)
        XCTAssertEqual(t.y, 0)
        XCTAssertEqual(t.scale, 2)
        XCTAssertEqual(t.rotation, 90)
        XCTAssertEqual(c.transform(at: s(4)).rotation, 180)
        // Replacing one keeps a single keyframe there, with the new easing.
        try p.setKeyframe(.x, of: clip.id, at: s(2), value: -0.5, easing: .linear)
        XCTAssertEqual(c.keyframes.x, [Keyframe(time: s(2), value: -0.5), Keyframe(time: s(4), value: 1)])
        XCTAssertThrowsError(try p.setKeyframe(.x, of: clip.id, at: s(2), value: .nan)) { XCTAssertEqual($0 as? EditError, .outOfRange) }
        XCTAssertThrowsError(try p.setKeyframe(.x, of: clip.id, at: s(-1), value: 0)) { XCTAssertEqual($0 as? EditError, .outOfRange) }
        // A keyframe at the clip's very end is fine.
        try p.setKeyframe(.y, of: clip.id, at: s(10), value: 0.25)
        XCTAssertEqual(c.keyframes.y.map(\.time), [s(10)])
        try p.removeKeyframe(.opacity, of: clip.id, at: s(2))
        try p.removeKeyframe(.opacity, of: clip.id, at: s(7))   // none there: nothing
        XCTAssertEqual(c.keyframes.opacity, [Keyframe(time: s(4), value: 1)])
        try p.clearKeyframes(.opacity, of: clip.id)
        XCTAssertEqual(c.opacity(at: s(3)), 0.8)
        // adjust changes the plain values only, never effects or keyframes.
        let before = c
        try p.adjust(clip.id) { $0.keyframes = .none; $0.effects = [Effect(kind: .glow)]; $0.volume = 3 }
        XCTAssertEqual(c.keyframes, before.keyframes)
        XCTAssertEqual(c.effects, [])
        XCTAssertEqual(c.volume, 3)
        // A sound clip only has volume.
        let song = try p.append(media: audio, toTrack: a1)
        XCTAssertThrowsError(try p.setKeyframe(.opacity, of: song.id, at: s(1), value: 0)) { XCTAssertEqual($0 as? EditError, .wrongTrackKind) }
        try p.setKeyframe(.volume, of: song.id, at: s(1), value: 0.5)
        XCTAssertEqual(p.problems(), [])
    }

    func testNTSCKeyframesLandOnFrames() throws {
        var (p, video, _, _, v1, _) = makeProject()
        p.settings.frameRate = .ntsc30
        let clip = try p.append(media: video, toTrack: v1)
        try p.setKeyframe(.opacity, of: clip.id, at: s(1.0001), value: 0)
        let frame = FrameRate.ntsc30.frame
        XCTAssertEqual(p.clip(clip.id)!.keyframes.opacity[0].time.flicks % frame.flicks, 0)
        XCTAssertEqual(p.problems(), [])
    }

    /// Keyframes are on the picture: cutting, trimming and changing speed leave each where its frame is.
    func testSplitTrimAndSpeedKeepKeyframesOnThePicture() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        let e = try p.addEffect(.vignette, to: clip.id)
        try p.setKeyframing(true, parameter: "intensity", of: e.id, in: clip.id, at: s(2))
        try p.setEffectParameter("intensity", of: e.id, in: clip.id, to: 2, at: s(6))
        try p.setKeyframe(.opacity, of: clip.id, at: s(2), value: 0)
        try p.setKeyframe(.opacity, of: clip.id, at: s(6), value: 1)
        let original = p.clip(clip.id)!
        func check(_ id: UUID, _ sourceTimes: [Double]) {
            let c = p.clip(id)!
            for source in sourceTimes {
                // The timeline time where that moment of the media is now.
                let time = c.start + (s(source) - c.sourceStart).scaled(by: 1 / c.speed)
                XCTAssertEqual(c.opacity(at: time), original.opacity(at: s(source)), accuracy: 1e-6, "\(source)")
                XCTAssertEqual(c.effects[0].value("intensity", at: c.sourceTime(at: time)),
                               original.effects[0].value("intensity", at: s(source)), accuracy: 1e-6)
            }
        }
        let halves = try p.split(clip.id, at: s(4))
        let left = p.clip(halves.left)!, right = p.clip(halves.right)!
        XCTAssertEqual(left.keyframes, original.keyframes)
        XCTAssertEqual(right.keyframes, original.keyframes)
        XCTAssertEqual(left.effects, original.effects)
        XCTAssertNotEqual(right.effects[0].id, left.effects[0].id)
        XCTAssertEqual(right.effects[0].parameters, left.effects[0].parameters)
        check(halves.left, [1, 3, 3.5])
        check(halves.right, [4.5, 5, 7])
        try p.trimStart(halves.right, to: s(5))
        check(halves.right, [5.5, 7])
        try p.setSpeed(halves.right, 2)
        check(halves.right, [5.5, 6, 7])
        try p.setSpeed(halves.left, 0.5)
        check(halves.left, [1, 3])
        XCTAssertEqual(p.problems(), [])
    }

    func testDuplicateAndDetachAudio() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1, linkSound: false)
        let e = try p.addEffect(.filmGrain, to: clip.id)
        try p.setKeyframe(.volume, of: clip.id, at: s(1), value: 0.2)
        try p.setKeyframe(.scale, of: clip.id, at: s(1), value: 3)
        let copy = try p.duplicate(clip.id)
        XCTAssertEqual(copy.effects.count, 1)
        XCTAssertNotEqual(copy.effects[0].id, e.id)
        XCTAssertEqual(copy.effects[0].kind, .filmGrain)
        XCTAssertEqual(copy.keyframes, p.clip(clip.id)!.keyframes)
        let sound = try p.detachAudio(clip.id)
        XCTAssertEqual(sound.effects, [])
        XCTAssertEqual(sound.keyframes, ClipKeyframes(volume: [Keyframe(time: s(1), value: 0.2)]))
        XCTAssertEqual(p.problems(), [])
    }

    func testOverwriteInsideAClipGivesNewEffectIDs() throws {
        var (p, video, _, image, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        try p.addEffect(.sharpen, to: clip.id)
        try p.insert(media: image, inTrack: v1, at: s(2), mode: .overwrite)
        try p.insert(media: image, inTrack: v1, at: s(0.5), mode: .ripple)
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(p.tracks[0].clips.filter { !$0.effects.isEmpty }.count, 3)
    }

    func testProblemsSeeBrokenEffects() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        let e = try p.addEffect(.glow, to: clip.id)
        var broken = p
        broken.tracks[0].clips[0].effects[0].parameters["extra"] = Animatable(value: 1)
        XCTAssertFalse(broken.problems().isEmpty)
        broken = p
        broken.tracks[0].clips[0].effects[0].parameters["radius"] = Animatable(value: 1, keyframes: [
            Keyframe(time: s(2), value: 1), Keyframe(time: s(1), value: 1)])
        XCTAssertFalse(broken.problems().isEmpty)
        broken = p
        broken.tracks[0].clips[0].effects.append(p.clip(clip.id)!.effects[0])
        XCTAssertFalse(broken.problems().isEmpty)
        broken = p
        broken.tracks[0].clips[0].keyframes.x = [Keyframe(time: s(1), value: 0), Keyframe(time: s(1), value: 1)]
        XCTAssertFalse(broken.problems().isEmpty)
        broken = p
        broken.tracks[0].clips[0].keyframes.opacity = [Keyframe(time: s(1), value: .nan)]
        XCTAssertFalse(broken.problems().isEmpty)
        _ = e
        XCTAssertEqual(p.problems(), [])
    }
}
