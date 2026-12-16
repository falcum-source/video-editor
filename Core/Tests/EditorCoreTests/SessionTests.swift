import XCTest
@testable import EditorCore
@testable import EditorSession

/// The JSON-lines session the Windows app talks to (EditorSession.swift).
final class SessionTests: XCTestCase {
    let session = EditorSession()
    let second = Time.perSecond

    /// Sends one request and gives the answer as a dictionary.
    @discardableResult
    func send(_ request: [String: Any], file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        let text = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
        let answer = session.handle(text)
        XCTAssertFalse(answer.contains("\n"), "an answer is one line", file: file, line: line)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(answer.utf8)) as? [String: Any], file: file, line: line)
    }

    @discardableResult
    func ok(_ request: [String: Any], file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        let answer = try send(request, file: file, line: line)
        XCTAssertEqual(answer["ok"] as? Bool, true, "\(answer["error"] ?? "")", file: file, line: line)
        XCTAssertEqual(session.project.problems(), [], file: file, line: line)
        return answer
    }

    func video(seconds: Int64, sound: Bool = true) -> [String: Any] {
        ["id": UUID().uuidString, "name": "clip.mp4", "kind": "video", "fileName": "clip.mp4",
         "duration": seconds * second, "width": 1920, "height": 1080, "hasAudio": sound]
    }

    var v1: UUID { session.project.videoTracks[0].id }
    func undoName() throws -> String? { (try send(["op": "state"])["state"] as? [String: Any])?["undoName"] as? String }
    var firstClip: Clip { session.project.videoTracks[0].clips[0] }

    func testANewProjectHasOneTrackOfEachKind() throws {
        let answer = try ok(["id": 7, "op": "new", "name": "Trip"])
        XCTAssertEqual(answer["id"] as? Int, 7)
        let state = try XCTUnwrap(answer["state"] as? [String: Any])
        let project = try XCTUnwrap(state["project"] as? [String: Any])
        XCTAssertEqual(project["name"] as? String, "Trip")
        XCTAssertEqual((project["tracks"] as? [Any])?.count, 2)
        XCTAssertEqual(state["canUndo"] as? Bool, false)
    }

    func testAddedVideoGoesOnTheTimelineWithItsSoundLinked() throws {
        try ok(["op": "new"])
        try ok(["op": "addMedia", "media": [video(seconds: 10)], "time": 0])
        XCTAssertEqual(session.project.media.count, 1)
        XCTAssertEqual(session.project.videoTracks[0].clips.count, 1)
        XCTAssertEqual(session.project.audioTracks[0].clips.count, 1)
        XCTAssertNotNil(firstClip.linkID)
        // An empty project took the video's size.
        XCTAssertEqual(session.project.settings.width, 1920)
        let undo = try ok(["op": "undo"])
        XCTAssertEqual((undo["state"] as? [String: Any])?["redoName"] as? String, "Add media")
        XCTAssertTrue(session.project.media.isEmpty)
    }

    func testMediaCanBeAddedWithoutPlacingIt() throws {
        try ok(["op": "new"])
        try ok(["op": "addMedia", "media": [video(seconds: 4)]])
        XCTAssertEqual(session.project.media.count, 1)
        XCTAssertTrue(session.project.isEmpty)
        let placed = try ok(["op": "place", "mediaID": session.project.media[0].id.uuidString, "time": 2 * second])
        XCTAssertEqual(placed["clipID"] as? String, firstClip.id.uuidString)
        XCTAssertEqual(firstClip.start, Time(seconds: 2))
    }

    func testSplitMoveTrimAndDelete() throws {
        try ok(["op": "new"])
        try ok(["op": "addMedia", "media": [video(seconds: 10, sound: false)], "time": 0])
        let id = firstClip.id
        let split = try ok(["op": "split", "clipID": id.uuidString, "time": 4 * second])
        let right = try XCTUnwrap(split["clipID"] as? String)
        XCTAssertEqual(session.project.videoTracks[0].clips.count, 2)
        try ok(["op": "move", "clipID": right, "trackID": v1.uuidString, "start": 6 * second])
        XCTAssertEqual(session.project.clip(UUID(uuidString: right)!)?.start, Time(seconds: 6))
        try ok(["op": "trimEnd", "clipID": id.uuidString, "time": 3 * second])
        XCTAssertEqual(firstClip.duration, Time(seconds: 3))
        try ok(["op": "remove", "clipID": id.uuidString, "ripple": true])
        XCTAssertEqual(firstClip.start, Time(seconds: 3))
    }

    func testAnImpossibleEditChangesNothing() throws {
        try ok(["op": "new"])
        try ok(["op": "addMedia", "media": [video(seconds: 5, sound: false)], "time": 0])
        let before = session.project
        // The left edge can't go before the start of the media.
        let answer = try send(["op": "trimStart", "clipID": UUID().uuidString, "time": 0])
        XCTAssertEqual(answer["ok"] as? Bool, false)
        XCTAssertEqual(answer["error"] as? String, "That clip is no longer there.")
        XCTAssertEqual(session.project, before)
        XCTAssertEqual(try send(["op": "dance"])["ok"] as? Bool, false)
        XCTAssertEqual(try send(["op": "move"])["ok"] as? Bool, false)
        XCTAssertEqual(session.handle("not json").contains("\"ok\":false"), true)
    }

    func testADragIsOneUndoStep() throws {
        try ok(["op": "new"])
        try ok(["op": "addMedia", "media": [video(seconds: 5, sound: false)], "time": 0])
        let id = firstClip.id.uuidString
        try ok(["op": "beginDrag"])
        for s in 1...5 { try ok(["op": "move", "clipID": id, "trackID": v1.uuidString, "start": Int64(s) * second]) }
        let end = try ok(["op": "endDrag", "name": "Move"])
        XCTAssertEqual((end["state"] as? [String: Any])?["undoName"] as? String, "Move")
        try ok(["op": "undo"])
        XCTAssertEqual(firstClip.start, .zero)
        try ok(["op": "redo"])
        XCTAssertEqual(firstClip.start, Time(seconds: 5))
    }

    func testSetClipKeepsWhatItMayNotChange() throws {
        try ok(["op": "new"])
        try ok(["op": "addMedia", "media": [video(seconds: 5, sound: false)], "time": 0])
        var clip = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(firstClip)) as? [String: Any])
        clip["volume"] = 9          // above the most there is
        clip["opacity"] = 0.5
        clip["start"] = 99 * second // its place changes through move only
        clip["fadeIn"] = 2 * second
        try ok(["op": "setClip", "clip": clip, "name": "Opacity"])
        XCTAssertEqual(firstClip.opacity, 0.5)
        XCTAssertEqual(firstClip.volume, 4)
        XCTAssertEqual(firstClip.start, .zero)
        XCTAssertEqual(firstClip.fadeIn, Time(seconds: 2))
    }

    func testSnapAnswersOnlyTheTime() throws {
        try ok(["op": "new"])
        try ok(["op": "addMedia", "media": [video(seconds: 5, sound: false)], "time": 0])
        let near = try ok(["op": "snap", "time": 5 * second + 1000, "tolerance": second / 10])
        XCTAssertNil(near["state"])
        XCTAssertEqual((near["time"] as? NSNumber)?.int64Value, 5 * second)
        let far = try ok(["op": "snap", "time": 3 * second, "tolerance": second / 10])
        XCTAssertNil(far["time"])
    }

    func testSaveAndOpenGiveTheSameProject() throws {
        try ok(["op": "new", "name": "Round trip"])
        try ok(["op": "addMedia", "media": [video(seconds: 5)], "time": 0])
        try ok(["op": "addMarker", "time": 2 * second, "name": "Here", "color": "red"])
        let project = session.project
        let file = try XCTUnwrap(try ok(["op": "save"])["file"] as? String)
        try ok(["op": "new"])
        try ok(["op": "open", "file": file])
        XCTAssertEqual(session.project, project)
        XCTAssertEqual(try send(["op": "open", "file": "{\"format\": 99}"])["ok"] as? Bool, false)
    }

    func testSpeedRampsReverseAndFreezeFrames() throws {
        try ok(["op": "new"])
        try ok(["op": "addMedia", "media": [video(seconds: 10)], "time": 0])
        let id = firstClip.id.uuidString
        // A ramp from 1× to 2×: the same piece of the media in less time, the linked sound with it.
        let keys: [[String: Any]] = [["time": 0, "speed": 1, "easing": "linear"],
                                     ["time": 4 * second, "speed": 2, "easing": ["cubicBezier": ["x1": 0.3, "y1": 0, "x2": 0.6, "y2": 1]]]]
        let ramped = try ok(["op": "setSpeedRamp", "clipID": id, "keys": keys])
        XCTAssertEqual((ramped["state"] as? [String: Any])?["undoName"] as? String, "Speed ramp")
        XCTAssertNotNil(firstClip.speedRamp)
        XCTAssertLessThan(firstClip.duration, Time(seconds: 10))
        XCTAssertEqual(session.project.audioTracks[0].clips[0].speedRamp, firstClip.speedRamp)
        try ok(["op": "clearSpeedRamp", "clipID": id])
        XCTAssertNil(firstClip.speedRamp)
        let preset = try ok(["op": "speedRampPreset", "clipID": id, "preset": "slowMoHit", "time": 3 * second])
        XCTAssertEqual((preset["state"] as? [String: Any])?["undoName"] as? String, "Slow-mo hit")
        try ok(["op": "setReversed", "clipID": id, "reversed": true])
        XCTAssertTrue(firstClip.reversed)
        try ok(["op": "setSlowMotionQuality", "clipID": id, "quality": "frameBlending"])
        XCTAssertEqual(firstClip.slowMotionQuality, .frameBlending)
        let frozen = try ok(["op": "freezeFrame", "time": second, "duration": 2 * second])
        let still = try XCTUnwrap(session.project.clip(UUID(uuidString: try XCTUnwrap(frozen["clipID"] as? String))!))
        XCTAssertTrue(still.freeze)
        XCTAssertEqual(still.duration, Time(seconds: 2))
        XCTAssertEqual(try send(["op": "speedRampPreset", "clipID": id, "preset": "sideways"])["ok"] as? Bool, false)
    }

    func testTrimTools() throws {
        try ok(["op": "new"])
        try ok(["op": "addMedia", "media": [video(seconds: 10, sound: false)], "time": 0])
        let left = firstClip.id.uuidString
        let right = try XCTUnwrap(try ok(["op": "split", "clipID": left, "time": 4 * second])["clipID"] as? String)
        try ok(["op": "roll", "clipID": left, "time": 5 * second])
        XCTAssertEqual(firstClip.end, Time(seconds: 5))
        XCTAssertEqual(try send(["op": "roll", "clipID": right, "time": 9 * second])["error"] as? String,
                       "A roll needs a clip that touches the next one.")
        try ok(["op": "slide", "clipID": right, "offset": -second])
        XCTAssertEqual(session.project.videoTracks[0].clips[1].start, Time(seconds: 4))
        try ok(["op": "slide", "clipID": right, "start": 5 * second])
        XCTAssertEqual(session.project.videoTracks[0].clips[1].start, Time(seconds: 5))
        // The left clip starts at the start of the media: it can't slip earlier.
        XCTAssertEqual(try send(["op": "slip", "clipID": left, "offset": -second])["error"] as? String,
                       "There's no room to go further that way.")
        try ok(["op": "slip", "clipID": right, "sourceStart": 4 * second])
        XCTAssertEqual(session.project.videoTracks[0].clips[1].sourceStart, Time(seconds: 4))
        try ok(["op": "rippleTrimStart", "clipID": right, "time": 6 * second])
        XCTAssertEqual(session.project.videoTracks[0].clips[1].start, Time(seconds: 5))
        XCTAssertEqual(session.project.videoTracks[0].clips[1].sourceStart, Time(seconds: 5))
        try ok(["op": "rippleTrimEnd", "clipID": left, "time": 4 * second])
        XCTAssertEqual(session.project.videoTracks[0].clips[1].start, Time(seconds: 4))
    }

    func testMarksLiftExtractAndThreePointEdits() throws {
        try ok(["op": "new"])
        try ok(["op": "addMedia", "media": [video(seconds: 10)], "time": 0])
        let media = session.project.media[0].id.uuidString
        XCTAssertEqual(try send(["op": "lift"])["error"] as? String, "Set in and out marks on the timeline first.")
        try ok(["op": "setInPoint", "time": 2 * second])
        try ok(["op": "setOutPoint", "time": 4 * second])
        XCTAssertEqual(session.project.markedRange, TimeRange(start: Time(seconds: 2), end: Time(seconds: 4)))
        try ok(["op": "lift"])
        XCTAssertEqual(session.project.videoTracks[0].clips.count, 2)
        XCTAssertEqual(session.project.videoTracks[0].clips[1].start, Time(seconds: 4))
        try ok(["op": "extract", "trackIDs": [v1.uuidString]])
        // The sound clips linked to the pictures moved along.
        XCTAssertEqual(session.project.videoTracks[0].clips[1].start, Time(seconds: 2))
        XCTAssertEqual(session.project.audioTracks[0].clips[1].start, Time(seconds: 2))
        try ok(["op": "setSourceIn", "mediaID": media, "time": second])
        try ok(["op": "setSourceOut", "mediaID": media, "time": 3 * second])
        let inserted = try ok(["op": "sourceEdit", "mediaID": media, "mode": "insert", "time": 0,
                                "videoTrackID": v1.uuidString, "audioTrackID": session.project.audioTracks[0].id.uuidString])
        let clip = try XCTUnwrap(session.project.clip(UUID(uuidString: try XCTUnwrap(inserted["clipID"] as? String))!))
        XCTAssertEqual(clip.start, Time(seconds: 2))   // at the in mark
        XCTAssertEqual(clip.sourceStart, Time(seconds: 1))
        XCTAssertEqual(clip.duration, Time(seconds: 2))
        XCTAssertNotNil(clip.linkID)
        try ok(["op": "setSourceOut", "mediaID": media, "time": 5 * second])
        let filled = try ok(["op": "sourceEdit", "mediaID": media, "mode": "overwrite", "fitToFill": true,
                             "videoTrackID": v1.uuidString])
        let fitted = try XCTUnwrap(session.project.clip(UUID(uuidString: try XCTUnwrap(filled["clipID"] as? String))!))
        XCTAssertEqual(fitted.speed, 2)   // four seconds of media in the two marked
        XCTAssertEqual(fitted.duration, Time(seconds: 2))
        try ok(["op": "clearSourceMarks", "mediaID": media])
        XCTAssertTrue(session.project.sourceMarks.isEmpty)
        try ok(["op": "markClip", "clipID": firstClip.id.uuidString])
        XCTAssertEqual(session.project.inPoint, .zero)
        try ok(["op": "clearInOut"])
        XCTAssertNil(session.project.inPoint)
    }

    func testTracksAndMarkers() throws {
        try ok(["op": "new"])
        try ok(["op": "addTrack", "kind": "video"])
        XCTAssertEqual(session.project.videoTracks.count, 2)
        let top = session.project.videoTracks[1].id.uuidString
        try ok(["op": "setTrack", "trackID": top, "locked": true, "name": "Overlay"])
        XCTAssertEqual(session.project.videoTracks[1].locked, true)
        XCTAssertEqual(session.project.videoTracks[1].name, "Overlay")
        try ok(["op": "removeTrack", "trackID": top])
        XCTAssertEqual(try send(["op": "removeTrack", "trackID": v1.uuidString])["ok"] as? Bool, false)
        try ok(["op": "addMarker", "time": second])
        let marker = session.project.markers[0].id.uuidString
        try ok(["op": "updateMarker", "markerID": marker, "name": "Chorus"])
        XCTAssertEqual(session.project.markers[0].name, "Chorus")
        try ok(["op": "removeMarker", "markerID": marker])
        XCTAssertTrue(session.project.markers.isEmpty)
    }

    func testNestOpenAndUnnest() throws {
        try ok(["op": "new"])
        try ok(["op": "addMedia", "media": [video(seconds: 4), video(seconds: 3)], "time": 0])
        let ids = session.project.videoTracks[0].clips.map(\.id.uuidString)
        let nested = try ok(["op": "nest", "clipIDs": ids, "name": "Intro"])
        let compound = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(nested["clipID"] as? String)))
        let seq = try XCTUnwrap(session.project.nested.first)
        XCTAssertEqual(seq.name, "Intro")
        XCTAssertEqual(session.project.videoTracks[0].clips.map(\.id), [compound])
        XCTAssertEqual(session.project.clip(compound)?.duration, Time(seconds: 7))
        // Editing inside: the edits work on the sequence's tracks, the timeline stays as it is.
        let opened = try ok(["op": "openSequence", "sequenceID": seq.id.uuidString])
        XCTAssertEqual((opened["state"] as? [String: Any])?["open"] as? String, seq.id.uuidString)
        let inner = session.project.nested[0].tracks[0].clips[0].id.uuidString
        try ok(["op": "split", "clipID": inner, "time": 2 * second])
        XCTAssertEqual(session.project.nested[0].tracks[0].clips.count, 3)
        XCTAssertEqual(session.project.videoTracks[0].clips.map(\.id), [compound])
        XCTAssertEqual(try send(["op": "nest", "clipIDs": [inner]])["ok"] as? Bool, true)
        try ok(["op": "undo"])
        try ok(["op": "closeSequence"])
        try ok(["op": "unnest", "clipID": compound.uuidString])
        XCTAssertEqual(session.project.videoTracks[0].clips.count, 3)
        XCTAssertEqual(try send(["op": "unnest", "clipID": session.project.videoTracks[0].clips[0].id.uuidString])["error"] as? String,
                       "That isn't a compound clip.")
        // Undoing the nest takes the sequence away, and with it the open one.
        try ok(["op": "openSequence", "sequenceID": seq.id.uuidString])
        for _ in 0..<4 { try ok(["op": "undo"]) }
        XCTAssertTrue(session.project.nested.isEmpty)
        XCTAssertNil((try send(["op": "state"])["state"] as? [String: Any])?["open"] as? String)
    }

    func testAdjustmentLayerMulticamPresetsAndMixer() throws {
        try ok(["op": "new"])
        try ok(["op": "addMedia", "media": [video(seconds: 6), video(seconds: 5, sound: false)]])
        let media = session.project.media.map(\.id.uuidString)
        let layer = try ok(["op": "insertAdjustmentLayer", "time": second, "duration": 2 * second, "trackID": v1.uuidString])
        let layerID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(layer["clipID"] as? String)))
        XCTAssertTrue(session.project.isAdjustmentLayer(try XCTUnwrap(session.project.clip(layerID))))
        try ok(["op": "applyEffectPreset", "clipID": layerID.uuidString, "effectPreset": "hitShake", "time": second])
        let shake = try XCTUnwrap(session.project.clip(layerID)?.effects.first)
        XCTAssertEqual(shake.kind, .cameraShake)
        XCTAssertEqual(shake.parameters["amount"]?.keyframes.count, 2)
        XCTAssertEqual(try send(["op": "applyEffectPreset", "clipID": layerID.uuidString, "effectPreset": "nope"])["ok"] as? Bool, false)
        XCTAssertEqual(try undoName(), "Hit shake")

        let made = try ok(["op": "createMulticam", "mediaIDs": media, "sync": "syncPoints", "times": [second, 0]])
        let seq = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(made["sequenceID"] as? String)))
        let info = try XCTUnwrap(session.project.nestedSequence(seq)?.multicam)
        XCTAssertEqual(info.angles.count, 2)
        XCTAssertNil(info.angles[1].audioTrackID)
        XCTAssertEqual(session.project.nestedSequence(seq)?.tracks[1].clips[0].start, Time(seconds: 1))
        let placed = try ok(["op": "place", "mediaID": seq.uuidString, "time": 4 * second])
        let clip = try XCTUnwrap(placed["clipID"] as? String)
        let switched = try ok(["op": "switchAngle", "clipID": clip, "angle": 1, "time": 6 * second])
        let shown = try XCTUnwrap(session.project.clip(UUID(uuidString: try XCTUnwrap(switched["clipID"] as? String))!))
        XCTAssertEqual(shown.multicamAngle, 1)
        XCTAssertEqual(shown.start, Time(seconds: 6))
        XCTAssertEqual(try send(["op": "switchAngle", "clipID": clip, "angle": 5, "time": 0])["ok"] as? Bool, false)
        try ok(["op": "setMulticamAudio", "sequenceID": seq.uuidString, "angle": 1, "followsVideo": true])
        XCTAssertEqual(session.project.nestedSequence(seq)?.multicam?.audioFollowsVideo, true)

        let a1 = session.project.audioTracks[0].id.uuidString
        try ok(["op": "setTrackVolume", "trackID": a1, "volume": 9])
        XCTAssertEqual(session.project.audioTracks[0].volume, 4)
        try ok(["op": "setTrackPan", "trackID": a1, "pan": -0.5])
        try ok(["op": "setTrackSolo", "trackID": a1, "solo": true, "exclusive": true])
        XCTAssertEqual(try undoName(), "Solo track")
        try ok(["op": "setTrackMuted", "trackID": a1, "muted": true])
        XCTAssertFalse(session.project.isAudible(session.project.audioTracks[0]))
        try ok(["op": "setMasterVolume", "volume": 0.5])
        XCTAssertEqual(session.project.masterVolume, 0.5)
        let sound = session.project.audioTracks[0].clips[0].id.uuidString
        try ok(["op": "changeClipGain", "clipID": sound, "decibels": 20])
        XCTAssertEqual(session.project.audioTracks[0].clips[0].volume, 4)   // as far up as it goes
    }

    // MARK: Importing another editor's timeline

    func testEffectsKeyframesMasksTitlesAndColour() throws {
        try ok(["op": "new"])
        try ok(["op": "addMedia", "media": [video(seconds: 10)], "time": 0])
        let clip = firstClip.id.uuidString
        let half = second / 2

        // Effects: added at their defaults, a setting kept in range, moved, turned off and keyframed.
        let blur = try XCTUnwrap(try ok(["op": "addEffect", "clipID": clip, "effectKind": "gaussianBlur"])["effectID"] as? String)
        let glow = try XCTUnwrap(try ok(["op": "addEffect", "clipID": clip, "effectKind": "glow"])["effectID"] as? String)
        XCTAssertEqual(try send(["op": "addEffect", "clipID": clip, "effectKind": "sparkle"])["ok"] as? Bool, false)
        try ok(["op": "setEffectParameter", "clipID": clip, "effectID": blur, "key": "radius", "value": 500])
        XCTAssertEqual(firstClip.effects[0].parameters["radius"]?.value, 100)
        XCTAssertEqual(try undoName(), "Effect setting")
        XCTAssertEqual(try send(["op": "setEffectParameter", "clipID": clip, "effectID": blur, "key": "nothing", "value": 1])["ok"] as? Bool, false)
        try ok(["op": "moveEffect", "clipID": clip, "effectID": glow, "index": -3])
        XCTAssertEqual(firstClip.effects.map(\.kind), [.glow, .gaussianBlur])
        try ok(["op": "setEffectEnabled", "clipID": clip, "effectID": glow, "enabled": false])
        XCTAssertEqual(try undoName(), "Turn off effect")
        try ok(["op": "setEffectKeyframing", "clipID": clip, "effectID": blur, "key": "radius", "on": true, "time": second])
        try ok(["op": "setEffectParameter", "clipID": clip, "effectID": blur, "key": "radius", "value": 50, "time": 3 * second])
        XCTAssertEqual(firstClip.effects[1].parameters["radius"]?.keyframes.count, 2)
        try ok(["op": "setEffectKeyframeEasing", "clipID": clip, "effectID": blur, "key": "radius", "easing": "hold", "time": second])
        XCTAssertEqual(firstClip.effects[1].parameters["radius"]?.keyframes[0].easing, .hold)
        try ok(["op": "removeEffectKeyframe", "clipID": clip, "effectID": blur, "key": "radius", "time": second])
        try ok(["op": "removeEffectKeyframe", "clipID": clip, "effectID": blur, "key": "radius", "time": 3 * second])
        // The last keyframe going leaves its value.
        XCTAssertEqual(firstClip.effects[1].parameters["radius"], Animatable(value: 50))
        try ok(["op": "removeEffect", "clipID": clip, "effectID": glow])
        let gone = try send(["op": "removeEffect", "clipID": clip, "effectID": glow])
        XCTAssertEqual(gone["error"] as? String, "That effect is no longer there.")

        // The clip's own keyframes: kept in range, off the clip refused.
        try ok(["op": "setKeyframe", "clipID": clip, "property": "scale", "time": second, "value": 500])
        try ok(["op": "setKeyframe", "clipID": clip, "property": "scale", "time": 2 * second, "value": 2, "easing": "easeIn"])
        XCTAssertEqual(firstClip.keyframes.scale.map(\.value), [100, 2])
        XCTAssertEqual(try send(["op": "setKeyframe", "clipID": clip, "property": "scale", "time": 20 * second, "value": 1])["ok"] as? Bool, false)
        XCTAssertEqual(try send(["op": "setKeyframe", "clipID": clip, "property": "loudness", "time": second, "value": 1])["ok"] as? Bool, false)
        try ok(["op": "setKeyframeEasing", "clipID": clip, "property": "scale", "time": second, "easing": "easeOut"])
        XCTAssertEqual(firstClip.keyframes.scale[0].easing, .easeOut)
        try ok(["op": "removeKeyframe", "clipID": clip, "property": "scale", "time": second])
        try ok(["op": "clearKeyframes", "clipID": clip, "property": "scale"])
        XCTAssertTrue(firstClip.keyframes.isEmpty)

        // Masks and blend modes: numbers kept in range, keyframes not changed by an update.
        try ok(["op": "setBlendMode", "clipID": clip, "blendMode": "screen"])
        XCTAssertEqual(firstClip.blendMode, .screen)
        let mask = try XCTUnwrap(try ok(["op": "addMask", "clipID": clip, "shape": "ellipse"])["maskID"] as? String)
        try ok(["op": "setMaskKeyframe", "clipID": clip, "maskID": mask, "parameter": "width", "time": half, "value": 9])
        XCTAssertEqual(firstClip.masks[0].width.keyframes.map(\.value), [4])
        try ok(["op": "updateMask", "clipID": clip, "maskID": mask, "mask": [
            "id": UUID().uuidString, "shape": "rectangle", "inverted": true, "amount": 900,
            "feather": ["value": -5, "keyframes": []], "width": ["value": 1, "keyframes": []]]])
        let updated = firstClip.masks[0]
        XCTAssertEqual(updated.id.uuidString, mask)
        XCTAssertEqual([updated.shape == .rectangle, updated.inverted], [true, true])
        XCTAssertEqual([updated.feather.value, updated.amount], [0, 200])
        XCTAssertEqual(updated.width.keyframes.count, 1)
        try ok(["op": "setMaskParameter", "clipID": clip, "maskID": mask, "parameter": "opacity", "value": 3])
        XCTAssertEqual(firstClip.masks[0].opacity.value, 1)
        try ok(["op": "setMaskKeyframeEasing", "clipID": clip, "maskID": mask, "parameter": "width", "time": half, "easing": "hold"])
        try ok(["op": "removeMaskKeyframe", "clipID": clip, "maskID": mask, "parameter": "width", "time": half])
        XCTAssertEqual(firstClip.masks[0].width, Animatable(value: 4))
        try ok(["op": "clearMaskKeyframes", "clipID": clip, "maskID": mask, "parameter": "width"])
        try ok(["op": "removeMask", "clipID": clip, "maskID": mask])
        XCTAssertEqual(try send(["op": "removeMask", "clipID": clip, "maskID": mask])["error"] as? String, "That mask is no longer there.")

        // Titles: placed on a video track, their numbers and colours kept in range, the media named after them.
        let title = try XCTUnwrap(try ok(["op": "insertTitle", "trackID": v1.uuidString, "time": 20 * second,
                                          "title": ["text": "\nHello\nthere", "fontName": "Futura-Medium", "size": 3,
                                                    "color": ["red": 2, "green": -1, "blue": 0.5, "alpha": 1],
                                                    "alignment": "leading", "background": ["red": 0, "green": 0, "blue": 0, "alpha": 0]]])["clipID"] as? String)
        let placed = try XCTUnwrap(session.project.clip(UUID(uuidString: title)!))
        XCTAssertEqual(placed.title?.size, 1)
        XCTAssertEqual(placed.title?.color, RGBA(1, 0, 0.5))
        XCTAssertEqual(session.project.mediaItem(placed.mediaID)?.name, "Hello")
        try ok(["op": "setTitle", "clipID": title, "title": ["text": "Bye", "fontName": "Futura-Medium", "size": 0.1,
                                                              "color": ["red": 1, "green": 1, "blue": 1, "alpha": 1], "alignment": "center",
                                                              "background": ["red": 0, "green": 0, "blue": 0, "alpha": 0],
                                                              "animation": ["inStyle": "pop", "outStyle": "fade", "inDuration": 20 * second, "outDuration": -1]]])
        XCTAssertEqual(try undoName(), "Edit title")
        let edited = try XCTUnwrap(session.project.clip(UUID(uuidString: title)!)?.title)
        XCTAssertEqual([edited.animation.inDuration, edited.animation.outDuration], [Time(seconds: 10), .zero])
        XCTAssertEqual(try send(["op": "setTitle", "clipID": clip, "title": ["text": "No", "fontName": "x", "size": 0.1,
                                                                              "color": ["red": 1, "green": 1, "blue": 1, "alpha": 1], "alignment": "center",
                                                                              "background": ["red": 0, "green": 0, "blue": 0, "alpha": 0]]])["ok"] as? Bool, false)

        // Colour: a look, its intensity animated, a grade kept in range, a colour match.
        try ok(["op": "setLUT", "clipID": clip, "lut": ["id": "builtin.mono", "name": "Mono", "intensity": 7]])
        XCTAssertEqual(firstClip.color.lut?.intensity, 1)
        XCTAssertEqual(try send(["op": "setLUT", "clipID": clip, "lut": ["id": "", "name": "None"]])["ok"] as? Bool, false)
        try ok(["op": "setLUTIntensityKeyframing", "clipID": clip, "on": true, "time": second])
        try ok(["op": "setLUTIntensity", "clipID": clip, "value": 0.25, "time": 2 * second])
        XCTAssertEqual(firstClip.color.lut?.intensityKeyframes.map(\.value), [1, 0.25])
        try ok(["op": "setLUTIntensityKeyframeEasing", "clipID": clip, "easing": "easeIn", "time": 2 * second])
        try ok(["op": "removeLUTIntensityKeyframe", "clipID": clip, "time": 2 * second])
        try ok(["op": "setLUTIntensityKeyframing", "clipID": clip, "on": false, "time": 0])
        XCTAssertEqual(firstClip.color.lut?.intensityKeyframes, [])
        try ok(["op": "setGrade", "clipID": clip, "grade": ["lift": ["red": 3, "green": 0, "blue": 0, "luma": -2],
                                                            "curves": ["luma": ["points": [["x": 1, "y": 1], ["x": 0, "y": 0.2], ["x": 1, "y": 0.9]]]]]])
        XCTAssertEqual(firstClip.color.grade.lift, ColorWheel(red: 1, luma: -1))
        XCTAssertEqual(firstClip.color.grade.curves.luma.points, [CurvePoint(0, 0.2), CurvePoint(1, 0.9)])
        let stats: [String: Any] = ["mean": [50, 0, 0], "deviation": [10, 5, 5]]
        try ok(["op": "setColorMatch", "clipID": clip, "colorMatch": ["source": stats, "target": stats, "strength": 4, "matchesLightness": true]])
        XCTAssertEqual(firstClip.color.grade.match?.strength, 1)
        try ok(["op": "setColorMatch", "clipID": clip])
        XCTAssertNil(firstClip.color.grade.match)
        try ok(["op": "setLUT", "clipID": clip])
        XCTAssertEqual(try undoName(), "Remove look")
        XCTAssertNil(firstClip.color.lut)
    }

    func testChangeSettingsAndLink() throws {
        try ok(["op": "new"])
        try ok(["op": "addMedia", "media": [video(seconds: 10)], "time": 0])
        let picture = firstClip.id.uuidString, sound = session.project.audioTracks[0].clips[0].id.uuidString
        try ok(["op": "unlink", "clipID": picture])
        try ok(["op": "link", "clipIDs": [picture, sound]])
        XCTAssertEqual(try undoName(), "Link")
        XCTAssertNotNil(firstClip.linkID)
        XCTAssertEqual(try send(["op": "link", "clipIDs": [UUID().uuidString]])["ok"] as? Bool, false)
        try ok(["op": "changeSettings", "width": 1280, "height": 720, "frameRate": ["numerator": 30000, "denominator": 1001]])
        XCTAssertEqual(try undoName(), "Project settings")
        XCTAssertEqual([session.project.settings.width, session.project.settings.height], [1280, 720])
        XCTAssertEqual(session.project.settings.frameRate, .ntsc30)
        XCTAssertEqual(try send(["op": "changeSettings", "width": 0, "height": 720])["ok"] as? Bool, false)
    }

    func testImportProjectFromAFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let edl = folder.appendingPathComponent("cut.edl")
        try Data("""
        TITLE: Session Cut
        001  AX       V     C        00:00:00:00 00:00:01:00 01:00:00:00 01:00:01:00
        * FROM CLIP NAME: a.mov
        002  AX       AA/V  C        00:00:05:00 00:00:06:00 01:00:01:00 01:00:02:00
        * FROM CLIP NAME: b.mov
        """.utf8).write(to: edl)
        let answer = try ok(["op": "importProject", "path": edl.path, "frameRate": ["numerator": 25, "denominator": 1]])
        XCTAssertEqual(session.project.name, "Session Cut")
        XCTAssertEqual(session.project.settings.frameRate, .fps25)
        XCTAssertEqual(session.project.videoTracks[0].clips.map(\.start), [.zero, Time(flicks: second)])
        XCTAssertTrue(session.project.media.allSatisfy { $0.fileName.isEmpty })
        let warnings = try XCTUnwrap(answer["warnings"] as? [String])
        XCTAssertFalse(warnings.contains { $0.contains("frame rate") }, "the rate was given")
        let imported = try XCTUnwrap(answer["imported"] as? [[String: Any]])
        XCTAssertEqual(imported.compactMap { $0["originalFileName"] as? String }, ["a.mov", "b.mov"])
        XCTAssertEqual(imported.first?["sourceTimesAreTimecode"] as? Bool, true)
        let state = try XCTUnwrap(answer["state"] as? [String: Any])
        XCTAssertEqual(state["canUndo"] as? Bool, false, "a new project, as when one is opened")

        let text = folder.appendingPathComponent("notes.txt")
        try Data("nothing here".utf8).write(to: text)
        XCTAssertEqual(try send(["op": "importProject", "path": text.path])["ok"] as? Bool, false)
        XCTAssertEqual(try send(["op": "importProject", "path": folder.appendingPathComponent("gone.edl").path])["ok"] as? Bool, false)
        XCTAssertEqual(session.project.name, "Session Cut", "a refused import changes nothing")
    }

    // MARK: Groups, the clipboard, bins, transcript edits, scene cuts and graphics

    func testGroupsMoveTogetherAndPasteAsANewGroup() throws {
        try ok(["op": "new"])
        try ok(["op": "addMedia", "media": [video(seconds: 4, sound: false), video(seconds: 4, sound: false)], "time": 0])
        let clips = session.project.videoTracks[0].clips
        XCTAssertEqual(clips.count, 2)
        let ids = clips.map(\.id.uuidString)
        let grouped = try ok(["op": "group", "clipIDs": ids])
        let group = try XCTUnwrap(grouped["itemID"] as? String)
        XCTAssertEqual(session.project.videoTracks[0].clips.map { $0.groupID?.uuidString }, [group, group])
        try ok(["op": "moveGrouped", "clipID": ids[1], "trackID": v1.uuidString, "start": 6 * second])
        XCTAssertEqual(session.project.videoTracks[0].clips.map(\.start), [Time(seconds: 2), Time(seconds: 6)])
        XCTAssertEqual(try undoName(), "Move")

        try ok(["op": "copy", "clipIDs": [ids[0]]])
        let pasted = try ok(["op": "paste", "time": 20 * second])
        let copies = try XCTUnwrap(pasted["clipIDs"] as? [String])
        XCTAssertEqual(copies.count, 2, "a copied clip brings its group along")
        let groups = Set(session.project.videoTracks[0].clips.compactMap(\.groupID))
        XCTAssertEqual(groups.count, 2, "pasted clips are a new group")
        XCTAssertEqual(try undoName(), "Paste")

        try ok(["op": "ungroup", "clipIDs": [ids[0]]])
        try ok(["op": "removeClips", "clipIDs": [ids[0], ids[1]], "ripple": true])
        XCTAssertEqual(session.project.videoTracks[0].clips.count, 2)
        try ok(["op": "ungroup", "clipIDs": [copies[0]]])
        XCTAssertEqual(try send(["op": "group", "clipIDs": [copies[0]]])["ok"] as? Bool, false, "one clip is no group")
    }

    func testCutPastesWhereAsked() throws {
        try ok(["op": "new"])
        try ok(["op": "addMedia", "media": [video(seconds: 4)], "time": 0])
        let id = firstClip.id.uuidString
        try ok(["op": "cut", "clipIDs": [id]])
        XCTAssertTrue(session.project.isEmpty, "a cut takes the linked sound too")
        try ok(["op": "paste", "time": 3 * second, "mode": "ripple"])
        XCTAssertEqual(firstClip.start, Time(seconds: 3))
        XCTAssertEqual(session.project.audioTracks[0].clips.count, 1)
        XCTAssertEqual(try undoName(), "Paste insert")
        try ok(["op": "duplicateClips", "clipIDs": [firstClip.id.uuidString], "start": 10 * second])
        XCTAssertEqual(session.project.videoTracks[0].clips.count, 2)
    }

    func testBinsSubclipsAndSmartBins() throws {
        try ok(["op": "new"])
        try ok(["op": "addMedia", "media": [video(seconds: 10)]])
        let media = session.project.media[0].id.uuidString
        let bin = try XCTUnwrap(try ok(["op": "addBin", "name": "Shots"])["itemID"] as? String)
        try ok(["op": "moveToBin", "itemIDs": [media], "binID": bin])
        let made = try ok(["op": "makeSubclips", "mediaID": media, "ranges": [["start": 0, "duration": 2 * second],
                                                                              ["start": 4 * second, "duration": 3 * second]],
                           "binName": "Scenes"])
        XCTAssertEqual((made["itemIDs"] as? [String])?.count, 2)
        XCTAssertEqual(session.project.panel.bins.count, 2)
        try ok(["op": "setRating", "itemIDs": [media], "rating": 9])
        XCTAssertEqual(session.project.panel.entry(UUID(uuidString: media)!)?.rating, 5)
        let sub = try XCTUnwrap((made["itemIDs"] as? [String])?.last)
        try ok(["op": "insertItem", "itemID": sub, "trackID": v1.uuidString, "time": 0])
        XCTAssertEqual(firstClip.sourceStart, Time(seconds: 4))
        XCTAssertEqual(firstClip.duration, Time(seconds: 3))
        try ok(["op": "addSmartBin", "name": "Good", "filter": ["minRating": 4]])
        XCTAssertEqual(session.project.panel.smartBins.count, 1)
        XCTAssertEqual(try send(["op": "removePanelItems", "itemIDs": [media]])["ok"] as? Bool, false, "used media stays")
        try ok(["op": "removeBin", "binID": bin])
        XCTAssertEqual(session.project.panel.bins.count, 1)
    }

    func testWordsAndSilencesComeOutAndScenesSplit() throws {
        try ok(["op": "new"])
        try ok(["op": "addMedia", "media": [video(seconds: 10)], "time": 0])
        let cut = try ok(["op": "extractRanges", "ranges": [["start": 2 * second, "duration": second]]])
        XCTAssertEqual((cut["ranges"] as? [Any])?.count, 1)
        XCTAssertEqual(session.project.duration, Time(seconds: 9))
        XCTAssertEqual(session.project.audioTracks[0].clips.count, 2, "the linked sound is cut too")
        try ok(["op": "liftRanges", "ranges": [["start": 0, "duration": second]]])
        XCTAssertEqual(firstClip.start, Time(seconds: 1))
        let pieces = try ok(["op": "splitAtSceneCuts", "clipID": firstClip.id.uuidString, "times": [Int64(1.5 * Double(second))]])
        XCTAssertEqual((pieces["clipIDs"] as? [String])?.count, 2)
    }

    func testGraphicsAndTheirShapes() throws {
        try ok(["op": "new"])
        let added = try ok(["op": "insertGraphic", "shapeKind": "star", "trackID": v1.uuidString, "time": 0])
        let clip = try XCTUnwrap(added["clipID"] as? String)
        let shape = try XCTUnwrap(firstClip.graphic?.shapes.first?.id.uuidString)
        try ok(["op": "setShapeParameter", "clipID": clip, "shapeID": shape, "shapeParameter": "opacity", "value": 3])
        XCTAssertEqual(firstClip.graphic?.shapes[0].value(.opacity), 1, "kept in range")
        try ok(["op": "setShapeKeyframing", "clipID": clip, "shapeID": shape, "shapeParameter": "x", "on": true, "time": 0])
        try ok(["op": "setShapeParameter", "clipID": clip, "shapeID": shape, "shapeParameter": "x", "value": 0.5, "time": 2 * second])
        XCTAssertEqual(firstClip.graphic?.shapes[0].parameters["x"]?.keyframes.count, 2)
        try ok(["op": "setGraphic", "clipID": clip, "graphic": NSNull()])
        XCTAssertNil(firstClip.graphic)
        XCTAssertEqual(try undoName(), "Edit graphic")
        let lower = try ok(["op": "addTemplate", "template": "lowerThird", "time": 0])
        XCTAssertEqual((lower["clipIDs"] as? [String])?.count, 3)
        XCTAssertEqual(try undoName(), "Add lower third")
    }

    func testSubmixesSendsAndStripEffects() throws {
        try ok(["op": "new"])
        let a1 = session.project.audioTracks[0].id.uuidString
        let bus = try XCTUnwrap(try ok(["op": "addSubmix"])["itemID"] as? String)
        XCTAssertEqual(session.project.mix.submixes.first?.name, "Submix 1")
        try ok(["op": "setTrackOutput", "trackID": a1, "output": bus])
        try ok(["op": "setSubmixVolume", "submixID": bus, "volume": 9])
        XCTAssertEqual(session.project.mix.submixes[0].volume, 4, "kept in range")
        XCTAssertEqual(try send(["op": "setSubmixOutput", "submixID": bus, "output": bus])["ok"] as? Bool, false,
                       "a submix can't go into itself")
        let send = try XCTUnwrap(try ok(["op": "addSend", "trackID": a1, "submixID": bus, "level": 0.5])["itemID"] as? String)
        try ok(["op": "setSendPreFader", "sendID": send, "trackID": a1, "preFader": true])
        XCTAssertEqual(session.project.trackMix(UUID(uuidString: a1)!).sends.first?.preFader, true)
        let effect = try XCTUnwrap(try ok(["op": "addMixEffect", "strip": "submix", "submixID": bus,
                                           "effectKind": "enhanceVoice"])["effectID"] as? String)
        try ok(["op": "setMixVoiceMic", "strip": "submix", "submixID": bus, "effectID": effect, "voiceMic": "headset"])
        XCTAssertEqual(session.project.mix.submixes[0].effects.first?.voiceMic, .headset)
        XCTAssertEqual(try undoName(), "Microphone")
        try ok(["op": "removeSubmix", "submixID": bus])
        XCTAssertTrue(session.project.mix.isEmpty, "the track's routing and send go with it")
    }

    func testAutoCensorBleepsTheSoundAndMasksTheCaption() throws {
        try ok(["op": "new"])
        try ok(["op": "addMedia", "media": [video(seconds: 10)], "time": 0])
        let words: [[String: Any]] = ["oh", "Fuck!", "this", "shit"].enumerated().map { i, w in
            ["text": w, "start": Int64(i) * second, "duration": second / 2]
        }
        // A caption over the clip, on a video track of its own.
        try ok(["op": "addTrack", "kind": "video"])
        let captions = try XCTUnwrap(session.project.videoTracks.first { $0.clips.isEmpty }).id
        try ok(["op": "insertTitle", "time": 0, "trackID": captions.uuidString,
                "title": ["text": "oh Fuck! this shit", "fontName": "Futura-Medium", "size": 0.08, "alignment": "center",
                          "color": ["red": 1, "green": 1, "blue": 1, "alpha": 1],
                          "background": ["red": 0, "green": 0, "blue": 0, "alpha": 0], "words": words]])
        try ok(["op": "autoCensor", "transcript": ["mediaID": UUID().uuidString, "locale": "en", "words": words],
                "cleanup": ["profanity": "mask"], "censorSound": "bleep", "pitch": 99999])
        let sound = try XCTUnwrap(session.project.audioTracks[0].clips.first)
        XCTAssertEqual(sound.censors?.count, 2)
        XCTAssertEqual(sound.censors?.first?.pitch, 4000, "kept in range")
        let caption = try XCTUnwrap(session.project.tracks.flatMap(\.clips).first { $0.title != nil }?.title)
        XCTAssertEqual(caption.text, "oh F***! this s***")
        XCTAssertEqual(try undoName(), "Censor words")
        XCTAssertEqual(try send(["op": "autoCensor", "transcript": ["mediaID": UUID().uuidString, "words": words],
                                 "censorSound": "custom"])["ok"] as? Bool, false, "a custom sound needs its samples")
    }

    func testReplaceClipAndAttributes() throws {
        try ok(["op": "new"])
        try ok(["op": "addMedia", "media": [video(seconds: 4), video(seconds: 8)], "time": 0])
        let first = firstClip.id.uuidString, second = session.project.videoTracks[0].clips[1].id.uuidString
        let other = session.project.media[1].id.uuidString
        let replaced = try ok(["op": "replaceClipMedia", "clipID": first, "mediaID": other])
        XCTAssertEqual((replaced["clipIDs"] as? [String])?.count, 2, "its linked sound follows")
        XCTAssertEqual(firstClip.mediaID.uuidString, other)
        XCTAssertEqual(try undoName(), "Replace with clip")

        try ok(["op": "setClip", "clip": try JSONSerialization.jsonObject(with: JSONEncoder().encode({ () -> Clip in
            var c = firstClip; c.opacity = 0.5; c.fadeIn = Time(seconds: 1); return c }()))])
        try ok(["op": "copy", "clipIDs": [first]])
        try ok(["op": "pasteAttributes", "clipIDs": [second], "attributes": ClipAttributes([.opacity, .fades]).rawValue])
        let pasted = try XCTUnwrap(session.project.clip(UUID(uuidString: second)!))
        XCTAssertEqual(pasted.opacity, 0.5)
        XCTAssertEqual(pasted.fadeIn, Time(seconds: 1))
        try ok(["op": "removeAttributes", "clipIDs": [second], "attributes": ClipAttributes.all.rawValue])
        XCTAssertEqual(session.project.clip(UUID(uuidString: second)!)?.opacity, 1)
        XCTAssertEqual(try undoName(), "Remove attributes")
    }
}
