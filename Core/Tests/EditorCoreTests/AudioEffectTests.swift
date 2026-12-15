import XCTest
@testable import EditorCore

final class AudioEffectTests: XCTestCase {
    func testDefaultsAndClamping() {
        for kind in AudioEffectKind.allCases {
            let effect = AudioEffect(kind: kind)
            XCTAssertTrue(effect.enabled)
            XCTAssertFalse(kind.title.isEmpty)
            XCTAssertFalse(kind.parameters.isEmpty)
            XCTAssertEqual(Set(effect.parameters.keys), Set(kind.parameters.map(\.key)))
            XCTAssertEqual(Set(kind.parameters.map(\.key)).count, kind.parameters.count, "\(kind) keys unique")
            for p in kind.parameters {
                XCTAssertTrue(p.range.contains(p.defaultValue), "\(kind) \(p.key)")
                XCTAssertEqual(effect.value(p.key, at: .zero), p.defaultValue)
            }
        }
        XCTAssertEqual(AudioEffectKind.equalizer.parameter("midFrequency")?.range, 200...5000)
        XCTAssertEqual(AudioEffectKind.delay.parameter("feedback")?.range, 0...0.95)
        XCTAssertEqual(AudioEffectKind.pitch.parameter("semitones")?.unit, "st")
        var gate = AudioEffect(kind: .noiseGate)
        gate.parameters["threshold"] = Animatable(value: 50)
        XCTAssertEqual(gate.value("threshold", at: .zero), 0)
        gate.parameters["threshold"] = Animatable(value: .nan)
        XCTAssertEqual(gate.value("threshold", at: .zero), -50)
        XCTAssertEqual(gate.value("nothing", at: .zero), 0)
    }

    func testOldFilesOpenWithoutAudioEffects() throws {
        var (p, video, _, _, v1, _) = makeProject()
        try p.append(media: video, toTrack: v1, linkSound: false)
        var json = try JSONSerialization.jsonObject(with: ProjectFile.encode(p)) as! [String: Any]
        var tracks = json["tracks"] as! [[String: Any]]
        var clips = tracks[0]["clips"] as! [[String: Any]]
        XCTAssertNotNil(clips[0]["audioEffects"])
        clips[0]["audioEffects"] = nil
        tracks[0]["clips"] = clips
        json["tracks"] = tracks
        let old = try ProjectFile.decode(JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(old, p)
        XCTAssertEqual(old.tracks[0].clips[0].audioEffects, [])
    }

    func testAudioEffectsSurviveSaving() throws {
        var (p, video, audio, _, v1, a1) = makeProject()
        let clip = try p.append(media: video, toTrack: v1, linkSound: false)
        let song = try p.append(media: audio, toTrack: a1)
        let eq = try p.addAudioEffect(.equalizer, to: clip.id)
        try p.addAudioEffect(.reverb, to: song.id)
        try p.setAudioEffectKeyframing(true, parameter: "mid", of: eq.id, in: clip.id, at: s(1))
        try p.setAudioEffectParameter("mid", of: eq.id, in: clip.id, to: 6, at: s(3))
        try p.setAudioEffectKeyframeEasing(.easeInOut, parameter: "mid", of: eq.id, in: clip.id, at: s(1))
        try p.setAudioEffectEnabled(eq.id, in: clip.id, false)
        XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(p)), p)
        XCTAssertEqual(p.problems(), [])
    }

    func testMissingOrExtraSettingsOpen() throws {
        let json = """
        {"id":"\(UUID().uuidString)","kind":"delay","parameters":{"time":{"value":500,"keyframes":[]},"old":{"value":1,"keyframes":[]}}}
        """
        let effect = try JSONDecoder().decode(AudioEffect.self, from: Data(json.utf8))
        XCTAssertTrue(effect.enabled)
        XCTAssertEqual(Set(effect.parameters.keys), ["time", "feedback", "mix"])
        XCTAssertEqual(effect.value("time", at: .zero), 500)
        XCTAssertEqual(effect.value("mix", at: .zero), 0.3)
    }

    func testOnlyClipsWithSound() throws {
        var (p, video, audio, image, v1, a1) = makeProject()
        let silent = MediaItem(name: "silent", kind: .video, fileName: "s.mov", duration: s(10), width: 1920, height: 1080,
                               frameRate: .fps30, hasAudio: false)
        p.media.append(silent)
        let clip = try p.append(media: video, toTrack: v1, linkSound: false)
        let song = try p.append(media: audio, toTrack: a1)
        let picture = try p.append(media: image, toTrack: v1)
        let quiet = try p.append(media: silent.id, toTrack: v1)
        let title = try p.insertTitle(TitleContent(), inTrack: v1, at: s(40))
        try p.addAudioEffect(.compressor, to: clip.id)
        try p.addAudioEffect(.compressor, to: song.id)
        for id in [picture.id, quiet.id, title.id] {
            XCTAssertThrowsError(try p.addAudioEffect(.reverb, to: id)) { XCTAssertEqual($0 as? EditError, .noSound) }
        }
        XCTAssertThrowsError(try p.addAudioEffect(.reverb, to: UUID())) { XCTAssertEqual($0 as? EditError, .noSuchClip) }
        // A muted clip still has sound to work on once it is heard again.
        try p.adjust(clip.id) { $0.muted = true }
        try p.addAudioEffect(.pitch, to: clip.id)
        XCTAssertEqual(p.problems(), [])
        var broken = p
        let at = broken.locate(picture.id)!
        broken.tracks[at.track].clips[at.clip].audioEffects = [AudioEffect(kind: .delay)]
        XCTAssertFalse(broken.problems().isEmpty)
    }

    func testAddRemoveMoveEnable() throws {
        var (p, _, audio, _, _, a1) = makeProject()
        let song = try p.append(media: audio, toTrack: a1)
        let a = try p.addAudioEffect(.highPass, to: song.id)
        let b = try p.addAudioEffect(.compressor, to: song.id)
        let c = try p.addAudioEffect(.reverb, to: song.id)
        func order() -> [UUID] { p.clip(song.id)!.audioEffects.map(\.id) }
        XCTAssertEqual(order(), [a.id, b.id, c.id])
        try p.moveAudioEffect(c.id, in: song.id, to: 0)
        XCTAssertEqual(order(), [c.id, a.id, b.id])
        try p.moveAudioEffect(c.id, in: song.id, to: 99)
        XCTAssertEqual(order(), [a.id, b.id, c.id])
        try p.moveAudioEffect(b.id, in: song.id, to: -3)
        XCTAssertEqual(order(), [b.id, a.id, c.id])
        try p.setAudioEffectEnabled(a.id, in: song.id, false)
        XCTAssertFalse(p.clip(song.id)!.audioEffects[1].enabled)
        try p.removeAudioEffect(b.id, from: song.id)
        XCTAssertEqual(order(), [a.id, c.id])
        XCTAssertThrowsError(try p.removeAudioEffect(b.id, from: song.id)) { XCTAssertEqual($0 as? EditError, .noSuchEffect) }
        // Picture effect ids are not audio effect ids.
        XCTAssertThrowsError(try p.setEffectEnabled(a.id, in: song.id, true)) { XCTAssertEqual($0 as? EditError, .noSuchEffect) }
        // adjust never changes audio effects.
        try p.adjust(song.id) { $0.audioEffects = []; $0.volume = 2 }
        XCTAssertEqual(order(), [a.id, c.id])
        let t = p.tracks.firstIndex { $0.id == a1 }!
        p.tracks[t].locked = true
        let before = p
        XCTAssertThrowsError(try p.addAudioEffect(.delay, to: song.id)) { XCTAssertEqual($0 as? EditError, .trackLocked) }
        XCTAssertThrowsError(try p.removeAudioEffect(a.id, from: song.id)) { XCTAssertEqual($0 as? EditError, .trackLocked) }
        XCTAssertThrowsError(try p.setAudioEffectParameter("frequency", of: a.id, in: song.id, to: 100, at: nil)) {
            XCTAssertEqual($0 as? EditError, .trackLocked)
        }
        XCTAssertEqual(p, before)
        XCTAssertEqual(p.problems(), [])
    }

    func testSetParameterAndKeyframes() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1, linkSound: false)
        let e = try p.addAudioEffect(.delay, to: clip.id)
        try p.setAudioEffectParameter("time", of: e.id, in: clip.id, to: 5000, at: nil)
        try p.setAudioEffectParameter("feedback", of: e.id, in: clip.id, to: 1, at: s(3))   // no keyframes: time unused
        var effect: AudioEffect { p.clip(clip.id)!.audioEffects[0] }
        XCTAssertEqual(effect.parameters["time"], Animatable(value: 2000))
        XCTAssertEqual(effect.parameters["feedback"], Animatable(value: 0.95))
        XCTAssertThrowsError(try p.setAudioEffectParameter("time", of: e.id, in: clip.id, to: .nan, at: nil)) {
            XCTAssertEqual($0 as? EditError, .outOfRange)
        }
        XCTAssertThrowsError(try p.setAudioEffectParameter("radius", of: e.id, in: clip.id, to: 1, at: nil)) {
            XCTAssertEqual($0 as? EditError, .outOfRange)
        }
        // Keyframes: on at the playhead with the value it had, then set per time.
        try p.setAudioEffectKeyframing(true, parameter: "mix", of: e.id, in: clip.id, at: s(1.01))
        var mix: Animatable { effect.parameters["mix"]! }
        XCTAssertEqual(mix.keyframes, [Keyframe(time: s(1), value: 0.3)])
        XCTAssertThrowsError(try p.setAudioEffectParameter("mix", of: e.id, in: clip.id, to: 0.5, at: nil)) {
            XCTAssertEqual($0 as? EditError, .outOfRange)
        }
        try p.setAudioEffectParameter("mix", of: e.id, in: clip.id, to: 1, at: s(3))
        XCTAssertEqual(effect.value("mix", at: s(2)), 0.65, accuracy: 1e-9)
        XCTAssertThrowsError(try p.setAudioEffectParameter("mix", of: e.id, in: clip.id, to: 1, at: s(11))) {
            XCTAssertEqual($0 as? EditError, .outOfRange)
        }
        try p.setAudioEffectKeyframeEasing(.hold, parameter: "mix", of: e.id, in: clip.id, at: s(1))
        XCTAssertEqual(effect.value("mix", at: s(2)), 0.3)
        try p.removeAudioEffectKeyframe(parameter: "mix", of: e.id, in: clip.id, at: s(1))
        XCTAssertEqual(mix.keyframes.map(\.time), [s(3)])
        // The last keyframe removed: the value stays.
        try p.removeAudioEffectKeyframe(parameter: "mix", of: e.id, in: clip.id, at: s(3))
        XCTAssertEqual(mix, Animatable(value: 1))
        // Off: keeps the value at that moment.
        try p.setAudioEffectKeyframing(true, parameter: "time", of: e.id, in: clip.id, at: s(0))
        try p.setAudioEffectParameter("time", of: e.id, in: clip.id, to: 1000, at: s(4))
        try p.setAudioEffectKeyframing(false, parameter: "time", of: e.id, in: clip.id, at: s(2))
        XCTAssertEqual(effect.parameters["time"], Animatable(value: 1500))
        XCTAssertEqual(p.problems(), [])
    }

    func testNTSCKeyframesLandOnFrames() throws {
        var (p, _, audio, _, _, a1) = makeProject()
        p.settings.frameRate = .ntsc30
        let song = try p.append(media: audio, toTrack: a1)
        let e = try p.addAudioEffect(.pitch, to: song.id)
        try p.setAudioEffectKeyframing(true, parameter: "semitones", of: e.id, in: song.id, at: s(1.0001))
        let k = p.clip(song.id)!.audioEffects[0].parameters["semitones"]!.keyframes[0]
        XCTAssertEqual(k.time.flicks % FrameRate.ntsc30.frame.flicks, 0)
        XCTAssertEqual(p.problems(), [])
    }

    func testSplitAndDuplicateGiveNewIDs() throws {
        var (p, video, _, image, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1, linkSound: false)
        let e = try p.addAudioEffect(.voiceEnhance, to: clip.id)
        try p.setAudioEffectKeyframing(true, parameter: "amount", of: e.id, in: clip.id, at: s(2))
        try p.setAudioEffectParameter("amount", of: e.id, in: clip.id, to: 1, at: s(6))
        let original = p.clip(clip.id)!
        let halves = try p.split(clip.id, at: s(4))
        let left = p.clip(halves.left)!, right = p.clip(halves.right)!
        XCTAssertEqual(left.audioEffects, original.audioEffects)
        XCTAssertNotEqual(right.audioEffects[0].id, e.id)
        XCTAssertEqual(right.audioEffects[0].parameters, original.audioEffects[0].parameters)
        // Keyframes stay on the sound: the same source moment has the same value.
        XCTAssertEqual(right.audioEffects[0].value("amount", at: right.sourceTime(at: s(5))),
                       original.audioEffects[0].value("amount", at: original.sourceTime(at: s(5))), accuracy: 1e-9)
        let copy = try p.duplicate(halves.right)
        XCTAssertNotEqual(copy.audioEffects[0].id, right.audioEffects[0].id)
        // Overwriting inside a clip cuts it in three: every piece has its own ids.
        try p.insert(media: image, inTrack: v1, at: s(1), mode: .overwrite)
        XCTAssertEqual(p.problems(), [])
    }

    func testDetachAudioMovesTheEffects() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1, linkSound: false)
        try p.addEffect(.glow, to: clip.id)
        let e = try p.addAudioEffect(.equalizer, to: clip.id)
        try p.setAudioEffectParameter("low", of: e.id, in: clip.id, to: 6, at: nil)
        let moved = p.clip(clip.id)!.audioEffects
        let sound = try p.detachAudio(clip.id)
        XCTAssertEqual(sound.audioEffects, moved)
        XCTAssertEqual(p.clip(sound.id)!.audioEffects, moved)
        XCTAssertEqual(p.clip(clip.id)!.audioEffects, [])
        XCTAssertEqual(p.clip(clip.id)!.effects.count, 1)
        XCTAssertEqual(sound.effects, [])
        XCTAssertEqual(p.problems(), [])
        // The detached sound's effects can be edited on the sound clip.
        try p.setAudioEffectEnabled(e.id, in: sound.id, false)
        XCTAssertThrowsError(try p.setAudioEffectEnabled(e.id, in: clip.id, false)) { XCTAssertEqual($0 as? EditError, .noSuchEffect) }
    }

    func testProblemsSeeBrokenAudioEffects() throws {
        var (p, _, audio, _, _, a1) = makeProject()
        let song = try p.append(media: audio, toTrack: a1)
        try p.addAudioEffect(.compressor, to: song.id)
        let t = p.tracks.firstIndex { $0.id == a1 }!
        var broken = p
        broken.tracks[t].clips[0].audioEffects[0].parameters["extra"] = Animatable(value: 1)
        XCTAssertFalse(broken.problems().isEmpty)
        broken = p
        broken.tracks[t].clips[0].audioEffects[0].parameters["ratio"] = Animatable(value: 50)
        XCTAssertFalse(broken.problems().isEmpty)
        broken = p
        broken.tracks[t].clips[0].audioEffects[0].parameters["ratio"] = Animatable(value: 2, keyframes: [
            Keyframe(time: s(2), value: 2), Keyframe(time: s(1), value: 3)])
        XCTAssertFalse(broken.problems().isEmpty)
        broken = p
        broken.tracks[t].clips[0].audioEffects.append(p.clip(song.id)!.audioEffects[0])
        XCTAssertFalse(broken.problems().isEmpty)
        XCTAssertEqual(p.problems(), [])
    }
}
