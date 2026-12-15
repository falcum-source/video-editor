import EditorCore
import Foundation

/// The editor's rules for an app that isn't written in Swift (the Windows app). It holds one project with its undo
/// history and takes one request at a time, as a line of JSON, answering with a line of JSON. The Windows app runs
/// it as a helper program (`EditorService`) and talks to it through its input and output.
///
/// A request is `{"id": 1, "op": "split", "clipID": "…", "time": 123}`; the answer is
/// `{"id": 1, "ok": true, "state": {…}}`, or `{"id": 1, "ok": false, "error": "…"}` when the edit isn't possible
/// (then nothing changed). `state` holds the whole project as its file stores it, and the undo and redo names.
public final class EditorSession {
    private var history = History(Project(name: "Untitled"))
    private var dragging = false
    /// The nested sequence being edited (`openSequence`): edits work on its tracks, as in the iPad app.
    private var open: UUID?

    public init() {}

    public var project: Project { history.project }

    /// What edits work on: the open nested sequence's tracks in place of the timeline's, or the project.
    private var view: Project { open.flatMap { project.focused(on: $0) } ?? project }

    /// One undo step, made inside the open nested sequence when there is one.
    @discardableResult
    private func perform<T>(_ name: String, _ change: (inout Project) throws -> T) throws -> T {
        guard let open else { return try history.perform(name, change) }
        return try history.perform(name) { root in
            guard var inside = root.focused(on: open) else { throw NestError.noSuchSequence }
            let result = try change(&inside)
            root.absorb(inside)
            return result
        }
    }

    /// One request line in, one answer line out. Never throws: a request it can't read gets an error answer.
    public func handle(_ line: String) -> String {
        let request: Request
        do {
            request = try JSONDecoder().decode(Request.self, from: Data(line.utf8))
        } catch {
            return encode(Response(id: nil, ok: false, error: "Unreadable request: \(error)"))
        }
        var response: Response
        do {
            response = try run(request)
        } catch let error as EditError {
            response = Response(ok: false, error: EditorSession.message(error))
        } catch let error as NestError {
            response = Response(ok: false, error: EditorSession.message(error))
        } catch let error as ProjectFile.Failure {
            switch error {
            case .newerFormat: response = Response(ok: false, error: "This project was saved by a newer version of the app.")
            }
        } catch {
            response = Response(ok: false, error: "\(error)")
        }
        response.id = request.id
        return encode(response)
    }

    // MARK: Requests

    struct Request: Decodable {
        var id: Int?
        var op: String
        var name: String?
        /// A project file's text, for `open`.
        var file: String?
        var media: [MediaItem]?
        var mediaID: UUID?
        var clipID: UUID?
        var trackID: UUID?
        var markerID: UUID?
        var time: Time?
        var start: Time?
        var tolerance: Time?
        var extra: [Time]?
        var ripple: Bool?
        var mode: String?
        var speed: Double?
        var clip: Clip?
        var kind: TrackKind?
        var muted: Bool?
        var hidden: Bool?
        var locked: Bool?
        var by: Int?
        var color: MarkerColor?
        var transition: Transition?
        var settings: ProjectSettings?
        /// Speed ramp keys, for `setSpeedRamp` (none clears the ramp).
        var keys: [SpeedKey]?
        var preset: SpeedRampPreset?
        var reversed: Bool?
        var quality: SlowMotionQuality?
        var duration: Time?
        /// For `slip` and `slide`: how far, in timeline time.
        var offset: Time?
        var sourceStart: Time?
        /// The tracks a lift or extract works on (every unlocked track when missing).
        var trackIDs: [UUID]?
        /// The tracks a three-point edit puts the picture and the sound on.
        var videoTrackID: UUID?
        var audioTrackID: UUID?
        var fitToFill: Bool?
        /// For `importProject`: the timeline file to read, and the frame rate for an EDL (guessed when missing).
        var path: String?
        var frameRate: FrameRate?
        /// For `nest`.
        var clipIDs: [UUID]?
        /// A nested sequence, for `openSequence` and `setMulticamAudio`.
        var sequenceID: UUID?
        /// For `createMulticam`: the files, how they are lined up ("start", "timecode", "syncPoints") and the
        /// timecodes or sync points, one per file.
        var mediaIDs: [UUID]?
        var sync: String?
        var times: [Time]?
        var angle: Int?
        var followsVideo: Bool?
        /// The mixer: a track's fader, its pan and solo; the master fader; a clip's gain change.
        var volume: Double?
        var pan: Double?
        var solo: Bool?
        var exclusive: Bool?
        var decibels: Double?
        /// A built-in effect preset's id, for `applyEffectPreset`.
        var effectPreset: String?
        /// A clip's look: an effect or a mask on it, an effect kind's name, a setting's key and value, a place in
        /// the effect stack, on or off, a keyframe's curve, a clip setting (`ClipProperty`) or a mask's number
        /// (`MaskParameter`) by name, and the rest whole.
        var effectID: UUID?
        var maskID: UUID?
        var effectKind: String?
        var key: String?
        var value: Double?
        var index: Int?
        var enabled: Bool?
        var on: Bool?
        var easing: Easing?
        var property: String?
        var parameter: String?
        var shape: MaskShape?
        var blendMode: BlendMode?
        var mask: Mask?
        var title: TitleContent?
        var lut: LUTReference?
        var grade: ColorGrade?
        var colorMatch: ColorMatch?
        /// For `changeSettings`: the frame's new size (both or neither); the new rate is `frameRate`.
        var width: Int?
        var height: Int?
        /// For `analyze` (Analysis.swift): an analysis to run on the numbers sent.
        var analysis: AnalysisRequest?
    }

    struct State: Encodable {
        var project: Project
        var canUndo: Bool
        var canRedo: Bool
        var undoName: String?
        var redoName: String?
        var dragging: Bool
        /// The nested sequence being edited, if any.
        var open: UUID?
    }

    struct Response: Encodable {
        var id: Int?
        var ok: Bool
        var error: String?
        var state: State?
        /// What an edit made or found: a new clip, a snapped time, a project file's text.
        var clipID: UUID?
        /// A nested sequence made (`createMulticam`).
        var sequenceID: UUID?
        /// An effect or a mask added.
        var effectID: UUID?
        var maskID: UUID?
        var time: Time?
        var file: String?
        /// For `importProject`: what was changed or left out, and the files the project still needs.
        var warnings: [String]?
        var imported: [ImportedFile]?
        /// What `analyze` found.
        var analysis: AnalysisAnswer?

        init(id: Int? = nil, ok: Bool = true, error: String? = nil) { self.id = id; self.ok = ok; self.error = error }
    }

    private func run(_ r: Request) throws -> Response {
        var out = Response()
        var changes = true
        switch r.op {
        case "state":
            break
        case "new":
            history = History(Project(name: r.name ?? "Untitled", settings: r.settings ?? ProjectSettings()))
            dragging = false
            open = nil
        case "open":
            history = History(try ProjectFile.decode(Data(try need(r.file).utf8)))
            dragging = false
            open = nil
        case "save":
            out.file = String(decoding: try ProjectFile.encode(project), as: UTF8.self)
            changes = false
        case "rename":
            let name = try need(r.name).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw EditError.outOfRange }
            try perform("Rename") { $0.name = name }

        case "addMedia":
            let items = try need(r.media)
            let place = r.time
            try perform("Add media") { project in
                project.media.append(contentsOf: items)
                guard let playhead = place else { return }
                EditorSession.placeAll(items, at: playhead, in: &project)
            }
        case "place":
            let id = try need(r.mediaID)
            let time = try need(r.time)
            out.clipID = try perform("Add clip") { project -> UUID in
                guard let item = project.mediaItem(id) else { throw EditError.noSuchMedia }
                guard let track = EditorSession.track(for: item.kind, in: project) else { throw EditError.trackLocked }
                _ = project.matchFirstVideo(item)
                return try project.insert(media: id, inTrack: track, at: time).id
            }
        case "move":
            let mode = try placeMode(r.mode)
            out.clipID = try perform("Move") {
                try $0.move(try need(r.clipID), toTrack: try need(r.trackID), start: try need(r.start), mode: mode).id
            }
        case "trimStart":
            try perform("Trim") { _ = try $0.trimStart(try need(r.clipID), to: try need(r.time)) }
        case "trimEnd":
            try perform("Trim") { _ = try $0.trimEnd(try need(r.clipID), to: try need(r.time), ripple: r.ripple ?? false) }
        case "split":
            let cut = project.settings.frameRate.snap(try need(r.time))
            if let id = r.clipID, let clip = view.clip(id), cut > clip.start, cut < clip.end {
                out.clipID = try perform("Split") { try $0.split(id, at: cut).right }
            } else {
                try perform("Split") { $0.splitAll(at: cut) }
            }
        case "remove":
            let ripple = r.ripple ?? false
            try perform(ripple ? "Ripple delete" : "Delete") { try $0.remove(try need(r.clipID), ripple: ripple) }
        case "duplicate":
            out.clipID = try perform("Duplicate") { try $0.duplicate(try need(r.clipID)).id }
        case "detachAudio":
            out.clipID = try perform("Detach audio") { try $0.detachAudio(try need(r.clipID)).id }
        case "unlink":
            try perform("Unlink") { try $0.unlink(try need(r.clipID)) }
        case "setSpeed":
            let speed = try need(r.speed)
            guard speed.isFinite else { throw EditError.outOfRange }
            try perform("Change speed") { _ = try $0.setSpeed(try need(r.clipID), speed) }
        case "setClip":
            // Volume, opacity, fades, transform, colour… of one clip: the core keeps what isn't changed this way
            // (its place, length, links, effects) as it was and keeps the values in range.
            let new = try need(r.clip)
            try perform(r.name ?? "Adjust") { project in
                try project.adjust(new.id) { $0 = new }
                guard let clip = project.clip(new.id), EditorSession.isDrawable(clip) else { throw EditError.outOfRange }
            }
        case "setTransition":
            try perform(r.transition == nil ? "Remove transition" : "Transition") {
                try $0.setTransition(try need(r.clipID), r.transition)
            }

        case "addTrack":
            let kind = try need(r.kind)
            try perform(kind == .video ? "Add video track" : "Add audio track") { _ = $0.addTrack(kind) }
        case "removeTrack":
            try perform("Remove track") { try $0.removeTrack(try need(r.trackID)) }
        case "moveTrack":
            try perform("Move track") { try $0.moveTrack(try need(r.trackID), by: try need(r.by)) }
        case "setTrack":
            let id = try need(r.trackID)
            guard let index = view.tracks.firstIndex(where: { $0.id == id }) else { throw EditError.noSuchTrack }
            try perform("Track") { project in
                if let muted = r.muted { project.tracks[index].muted = muted }
                if let hidden = r.hidden { project.tracks[index].hidden = hidden }
                if let locked = r.locked { project.tracks[index].locked = locked }
                if let name = r.name, !name.isEmpty { project.tracks[index].name = name }
            }

        case "addMarker":
            let time = project.settings.frameRate.snap(try need(r.time))
            try perform("Add marker") { _ = $0.addMarker(at: time, name: r.name ?? "", color: r.color ?? .blue) }
        case "updateMarker":
            let id = try need(r.markerID)
            try perform("Marker") { project in
                project.updateMarker(id) { marker in
                    if let name = r.name { marker.name = name }
                    if let color = r.color { marker.color = color }
                    if let time = r.time { marker.time = time }
                }
            }
        case "removeMarker":
            let id = try need(r.markerID)
            try perform("Delete marker") { $0.removeMarker(id) }


        // Time remapping (TimeRemap.swift).
        case "setSpeedRamp":
            let keys = try need(r.keys)
            try perform(keys.isEmpty ? "Remove speed ramp" : "Speed ramp") { _ = try $0.setSpeedRamp(try need(r.clipID), keys) }
        case "clearSpeedRamp":
            try perform("Remove speed ramp") { _ = try $0.clearSpeedRamp(try need(r.clipID)) }
        case "speedRampPreset":
            let preset = try need(r.preset)
            try perform(preset.title) { _ = try $0.applySpeedRampPreset(preset, to: try need(r.clipID), at: r.time) }
        case "setReversed":
            let on = try need(r.reversed)
            try perform(on ? "Reverse" : "Play forwards") { _ = try $0.setReversed(try need(r.clipID), on) }
        case "setSlowMotionQuality":
            let quality = try need(r.quality)
            try perform("Slow motion") { try $0.setSlowMotionQuality(try need(r.clipID), quality) }
        case "freezeFrame":
            let time = try need(r.time), duration = try need(r.duration)
            out.clipID = try perform("Freeze frame") { try $0.freezeFrame(at: time, duration: duration, in: r.clipID).id }

        // Trim tools (TrimTools.swift).
        case "roll":
            try perform("Roll edit") { _ = try $0.roll(try need(r.clipID), to: try need(r.time)) }
        case "slip":
            let id = try need(r.clipID)
            if let offset = r.offset {
                try perform("Slip") { _ = try $0.slip(id, by: offset) }
            } else {
                let sourceStart = try need(r.sourceStart)
                try perform("Slip") { _ = try $0.slip(id, toSourceStart: sourceStart) }
            }
        case "slide":
            let id = try need(r.clipID)
            if let offset = r.offset {
                try perform("Slide") { _ = try $0.slide(id, by: offset) }
            } else {
                let start = try need(r.start)
                try perform("Slide") { _ = try $0.slide(id, toStart: start) }
            }
        case "rippleTrimStart":
            try perform("Ripple trim") { _ = try $0.rippleTrimStart(try need(r.clipID), to: try need(r.time)) }
        case "rippleTrimEnd":
            try perform("Ripple trim") { _ = try $0.rippleTrimEnd(try need(r.clipID), to: try need(r.time)) }

        // In and out marks, lift, extract and three-point edits (Marks.swift).
        case "setInPoint":
            try perform("Mark in") { $0.setInPoint(r.time) }
        case "setOutPoint":
            try perform("Mark out") { $0.setOutPoint(r.time) }
        case "clearInOut":
            try perform("Clear in and out") { $0.clearInOut() }
        case "markClip":
            try perform("Mark clip") { try $0.markClip(try need(r.clipID)) }
        case "lift":
            try perform("Lift") { _ = try $0.lift(tracks: r.trackIDs) }
        case "extract":
            try perform("Extract") { _ = try $0.extract(tracks: r.trackIDs) }
        case "setSourceIn":
            try perform("Mark source in") { try $0.setSourceIn(try need(r.mediaID), r.time) }
        case "setSourceOut":
            try perform("Mark source out") { try $0.setSourceOut(try need(r.mediaID), r.time) }
        case "clearSourceMarks":
            let id = try need(r.mediaID)
            try perform("Clear source marks") { $0.clearSourceMarks(id) }
        case "sourceEdit":
            // Insert, overwrite or fit to fill. An empty project takes the video's rate and size first, as when
            // media is placed.
            let id = try need(r.mediaID)
            let mode = try sourceEditMode(r.mode)
            let fit = r.fitToFill ?? false
            let playhead = r.time ?? .zero
            out.clipID = try perform(fit ? "Fit to fill" : mode.title) { project -> UUID? in
                if let item = project.mediaItem(id) { _ = project.matchFirstVideo(item) }
                return try project.sourceEdit(media: id, mode: mode, at: playhead, videoTrack: r.videoTrackID,
                                              audioTrack: r.audioTrackID, fitToFill: fit).first?.id
            }

        // Nested sequences, adjustment layers and multicam (Nesting.swift, Adjustment.swift, Multicam.swift).
        case "openSequence":
            let id = try need(r.sequenceID)
            guard project.nestedSequence(id) != nil else { throw NestError.noSuchSequence }
            open = id
        case "closeSequence":
            open = nil
        case "insertAdjustmentLayer":
            let mode = try placeMode(r.mode)
            let time = try need(r.time), track = try need(r.trackID)
            out.clipID = try perform("Add adjustment layer") {
                try $0.insertAdjustmentLayer(at: time, duration: r.duration ?? Project.stillDuration, track: track, mode: mode).id
            }
        case "nest":
            let ids = try need(r.clipIDs)
            out.clipID = try perform("Nest") { try $0.nest(clipIDs: ids, name: r.name) }
        case "unnest":
            let id = try need(r.clipID)
            out.clipID = try perform("Unnest") { try $0.unnest(id).first }
        case "createMulticam":
            let ids = try need(r.mediaIDs)
            let sync: MulticamSync
            switch r.sync {
            case nil, "start": sync = .start
            case "timecode": sync = .timecode(try need(r.times))
            case "syncPoints": sync = .syncPoints(try need(r.times))
            case let other?: throw Unknown.op("sync \(other)")
            }
            out.sequenceID = try perform("Create multicam") { try $0.createMulticam(media: ids, sync: sync, name: r.name) }
        case "switchAngle":
            let id = try need(r.clipID), angle = try need(r.angle), time = try need(r.time)
            out.clipID = try perform("Switch angle") { try $0.switchAngle(id, to: angle, at: time) }
        case "setMulticamAudio":
            let id = try need(r.sequenceID), angle = try need(r.angle)
            try perform("Multicam sound") { try $0.setMulticamAudio(id, angle: angle, followsVideo: r.followsVideo ?? false) }

        // Effect presets (EffectPresets.swift).
        case "applyEffectPreset":
            guard let preset = EffectPreset.builtIn(try need(r.effectPreset)) else { throw EditError.outOfRange }
            let id = try need(r.clipID)
            try perform(preset.name) { _ = try $0.applyEffectPreset(preset, to: id, at: r.time ?? .zero) }

        // Effects (Effects.swift).
        case "addEffect":
            guard let kind = EffectKind(rawValue: try need(r.effectKind)) else { throw EditError.outOfRange }
            let id = try need(r.clipID)
            out.effectID = try perform("Add effect") { try $0.addEffect(kind, to: id).id }
        case "removeEffect":
            let id = try need(r.clipID), effect = try need(r.effectID)
            try perform("Remove effect") { try $0.removeEffect(effect, from: id) }
        case "moveEffect":
            let id = try need(r.clipID), effect = try need(r.effectID), index = try need(r.index)
            try perform("Move effect") { try $0.moveEffect(effect, in: id, to: index) }
        case "setEffectEnabled":
            let id = try need(r.clipID), effect = try need(r.effectID), on = try need(r.enabled)
            try perform(on ? "Turn on effect" : "Turn off effect") { try $0.setEffectEnabled(effect, in: id, on) }
        case "setEffectParameter":
            let id = try need(r.clipID), effect = try need(r.effectID), key = try need(r.key), value = try need(r.value)
            try perform("Effect setting") { try $0.setEffectParameter(key, of: effect, in: id, to: value, at: r.time) }
        case "setEffectKeyframing":
            let id = try need(r.clipID), effect = try need(r.effectID), key = try need(r.key), on = try need(r.on)
            let time = try need(r.time)
            try perform("Keyframes") { try $0.setKeyframing(on, parameter: key, of: effect, in: id, at: time) }
        case "setEffectKeyframeEasing":
            let id = try need(r.clipID), effect = try need(r.effectID), key = try need(r.key), easing = try need(r.easing)
            let time = try need(r.time)
            try perform("Keyframe easing") { try $0.setEffectKeyframeEasing(easing, parameter: key, of: effect, in: id, at: time) }
        case "removeEffectKeyframe":
            let id = try need(r.clipID), effect = try need(r.effectID), key = try need(r.key), time = try need(r.time)
            try perform("Remove keyframe") { try $0.removeEffectKeyframe(parameter: key, of: effect, in: id, at: time) }

        // A clip's own keyframes (Keyframes.swift).
        case "setKeyframe":
            let id = try need(r.clipID), property = try clipProperty(r.property), time = try need(r.time), value = try need(r.value)
            try perform("Keyframe") { try $0.setKeyframe(property, of: id, at: time, value: value, easing: r.easing ?? .linear) }
        case "setKeyframeEasing":
            let id = try need(r.clipID), property = try clipProperty(r.property), time = try need(r.time), easing = try need(r.easing)
            try perform("Keyframe easing") { try $0.setKeyframeEasing(easing, property, of: id, at: time) }
        case "removeKeyframe":
            let id = try need(r.clipID), property = try clipProperty(r.property), time = try need(r.time)
            try perform("Remove keyframe") { try $0.removeKeyframe(property, of: id, at: time) }
        case "clearKeyframes":
            let id = try need(r.clipID), property = try clipProperty(r.property)
            try perform("Clear keyframes") { try $0.clearKeyframes(property, of: id) }

        // Blend modes and masks (Masks.swift).
        case "setBlendMode":
            let id = try need(r.clipID), mode = try need(r.blendMode)
            try perform("Blend mode") { try $0.setBlendMode(mode, of: id) }
        case "addMask":
            let id = try need(r.clipID), shape = try need(r.shape)
            out.maskID = try perform("Add mask") { try $0.addMask(shape, to: id).id }
        case "removeMask":
            let id = try need(r.clipID), mask = try need(r.maskID)
            try perform("Remove mask") { try $0.removeMask(mask, from: id) }
        case "updateMask":
            let id = try need(r.clipID), mask = try need(r.maskID), new = try need(r.mask)
            try perform("Mask") { try $0.updateMask(mask, in: id) { $0 = new } }
        case "setMaskParameter":
            let id = try need(r.clipID), mask = try need(r.maskID), p = try maskParameter(r.parameter), value = try need(r.value)
            try perform("Mask") { try $0.setMaskParameter(p, of: mask, in: id, to: value, at: r.time) }
        case "setMaskKeyframe":
            let id = try need(r.clipID), mask = try need(r.maskID), p = try maskParameter(r.parameter)
            let time = try need(r.time), value = try need(r.value)
            try perform("Keyframe") { try $0.setMaskKeyframe(p, of: mask, in: id, at: time, value: value, easing: r.easing ?? .linear) }
        case "setMaskKeyframeEasing":
            let id = try need(r.clipID), mask = try need(r.maskID), p = try maskParameter(r.parameter)
            let time = try need(r.time), easing = try need(r.easing)
            try perform("Keyframe easing") { try $0.setMaskKeyframeEasing(easing, p, of: mask, in: id, at: time) }
        case "removeMaskKeyframe":
            let id = try need(r.clipID), mask = try need(r.maskID), p = try maskParameter(r.parameter), time = try need(r.time)
            try perform("Remove keyframe") { try $0.removeMaskKeyframe(p, of: mask, in: id, at: time) }
        case "clearMaskKeyframes":
            let id = try need(r.clipID), mask = try need(r.maskID), p = try maskParameter(r.parameter)
            try perform("Clear keyframes") { try $0.clearMaskKeyframes(p, of: mask, in: id) }

        // Titles (Looks.swift).
        case "insertTitle":
            let mode = try placeMode(r.mode)
            let track = try need(r.trackID), time = try need(r.time)
            let content = r.title ?? TitleContent()
            out.clipID = try perform("Add title") {
                try $0.insertTitle(content, inTrack: track, at: time, duration: r.duration ?? Project.stillDuration, mode: mode).id
            }
        case "setTitle":
            let id = try need(r.clipID), content = try need(r.title)
            try perform("Edit title") { try $0.setTitle(id, content) }

        // Colour (ColorEdits.swift).
        case "setLUT":
            let id = try need(r.clipID)
            try perform(r.lut == nil ? "Remove look" : "Look") { try $0.setLUT(r.lut, of: id) }
        case "setLUTIntensity":
            let id = try need(r.clipID), value = try need(r.value)
            try perform("Look intensity") { try $0.setLUTIntensity(value, of: id, at: r.time) }
        case "setLUTIntensityKeyframing":
            let id = try need(r.clipID), on = try need(r.on), time = try need(r.time)
            try perform("Keyframes") { try $0.setLUTIntensityKeyframing(on, of: id, at: time) }
        case "setLUTIntensityKeyframeEasing":
            let id = try need(r.clipID), easing = try need(r.easing), time = try need(r.time)
            try perform("Keyframe easing") { try $0.setLUTIntensityKeyframeEasing(easing, of: id, at: time) }
        case "removeLUTIntensityKeyframe":
            let id = try need(r.clipID), time = try need(r.time)
            try perform("Remove keyframe") { try $0.removeLUTIntensityKeyframe(of: id, at: time) }
        case "setGrade":
            let id = try need(r.clipID), grade = try need(r.grade)
            try perform("Grade") { try $0.setGrade(grade, of: id) }
        case "setColorMatch":
            let id = try need(r.clipID)
            try perform(r.colorMatch == nil ? "Remove colour match" : "Match colour") { try $0.setColorMatch(r.colorMatch, of: id) }

        // Project settings and links (ProjectSettingsChange.swift, Links.swift).
        case "changeSettings":
            let size = r.width.flatMap { w in r.height.map { (width: w, height: $0) } }
            // On the whole project even while a nested sequence is open: every timeline moves to the new frames.
            try history.perform("Project settings") { try $0.changeSettings(size: size, rate: r.frameRate) }
        case "link":
            let ids = try need(r.clipIDs)
            try perform("Link") { _ = try $0.link(ids) }

        // The mixer (Mixer.swift).
        case "setTrackVolume":
            let id = try need(r.trackID), volume = try need(r.volume)
            try perform("Track volume") { try $0.setTrackVolume(id, to: volume) }
        case "setTrackPan":
            let id = try need(r.trackID), pan = try need(r.pan)
            try perform("Pan") { try $0.setTrackPan(id, to: pan) }
        case "setTrackMuted":
            let id = try need(r.trackID), muted = try need(r.muted)
            try perform(muted ? "Mute track" : "Unmute track") { try $0.setTrackMuted(id, muted) }
        case "setTrackSolo":
            let id = try need(r.trackID), solo = try need(r.solo)
            try perform(solo ? "Solo track" : "Unsolo track") { try $0.setTrackSolo(id, solo, exclusive: r.exclusive ?? false) }
        case "setMasterVolume":
            let volume = try need(r.volume)
            try perform("Master volume") { try $0.setMasterVolume(volume) }
        case "changeClipGain":
            let id = try need(r.clipID), db = try need(r.decibels)
            try perform("Clip gain") { _ = try $0.changeClipGain(id, by: db) }

        // Another editor's timeline (Import/): a new project, as `open` gives, with the importer's warnings.
        case "importProject":
            let path = try need(r.path)
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let result = try ProjectImporter.importProject(data: data, fileName: (path as NSString).lastPathComponent,
                                                           frameRate: r.frameRate)
            history = History(result.project)
            dragging = false
            open = nil
            out.warnings = result.warnings
            out.imported = result.media.map(ImportedFile.init)

        case "beginDrag":
            history.beginDrag()
            dragging = true
        case "endDrag":
            history.endDrag(r.name ?? "Edit")
            dragging = false
        case "cancelDrag":
            history.cancelDrag()
            dragging = false
        case "undo":
            history.undo()
            dragging = false
        case "redo":
            history.redo()
            dragging = false

        case "snap":
            // Asked many times a second while something is dragged: the answer is only the time.
            let points = view.snapPoints(ignoring: r.clipID, extra: r.extra ?? [])
            out.time = Project.snap(try need(r.time), to: points, tolerance: try need(r.tolerance))
            changes = false
        case "analyze":
            out.analysis = try analysis(try need(r.analysis))
            changes = false
        case "problems":
            // For checks: what the core finds wrong with the project, in `error`; ok when nothing.
            let problems = project.problems()
            out.ok = problems.isEmpty
            out.error = problems.isEmpty ? nil : problems.joined(separator: "\n")
            changes = false
        default:
            throw Unknown.op(r.op)
        }
        // Undo can take away the sequence being edited.
        if let id = open, project.nestedSequence(id) == nil { open = nil }
        if changes {
            out.state = State(project: project, canUndo: history.canUndo, canRedo: history.canRedo,
                              undoName: history.undoName, redoName: history.redoName, dragging: dragging, open: open)
        }
        return out
    }

    /// `ImportedMedia` as the answer to `importProject` writes it.
    struct ImportedFile: Encodable {
        var id: UUID
        var name: String
        var originalPath: String
        var originalFileName: String
        var kind: MediaKind
        var duration: Time?
        var width: Int
        var height: Int
        var frameRate: FrameRate?
        var hasAudio: Bool
        var reel: String?
        var sourceTimesAreTimecode: Bool

        init(_ m: ImportedMedia) {
            id = m.id; name = m.name; originalPath = m.originalPath; originalFileName = m.originalFileName
            kind = m.kind; duration = m.duration; width = m.width; height = m.height; frameRate = m.frameRate
            hasAudio = m.hasAudio; reel = m.reel; sourceTimesAreTimecode = m.sourceTimesAreTimecode
        }
    }

    enum Unknown: Error, CustomStringConvertible {
        case op(String), missing
        var description: String {
            switch self {
            case .op(let op): return "Unknown request: \(op)"
            case .missing: return "A value the request needs is missing."
            }
        }
    }

    private func need<T>(_ value: T?) throws -> T {
        guard let value else { throw Unknown.missing }
        return value
    }

    private func clipProperty(_ name: String?) throws -> ClipProperty {
        let name = try need(name)
        guard let property = ClipProperty(rawValue: name) else { throw Unknown.op("property \(name)") }
        return property
    }

    private func maskParameter(_ name: String?) throws -> MaskParameter {
        let name = try need(name)
        guard let parameter = MaskParameter(rawValue: name) else { throw Unknown.op("parameter \(name)") }
        return parameter
    }

    private func placeMode(_ name: String?) throws -> PlaceMode {
        switch name {
        case nil, "nearestFree": return .nearestFree
        case "ripple": return .ripple
        case "overwrite": return .overwrite
        default: throw Unknown.op("mode \(name!)")
        }
    }

    private func sourceEditMode(_ name: String?) throws -> SourceEditMode {
        switch name {
        case nil, "insert": return .insert
        case "overwrite": return .overwrite
        default: throw Unknown.op("mode \(name!)")
        }
    }

    // MARK: Placing new media (as the iPad app does it)

    /// The first track of the kind a media file goes on that isn't locked.
    static func track(for kind: MediaKind, in project: Project) -> UUID? {
        let tracks = kind == .audio ? project.audioTracks : project.videoTracks
        return tracks.first(where: { !$0.locked })?.id
    }

    /// New media onto the timeline: the first as near to the playhead as there is room, each next one after the one
    /// before it on its track. An empty project takes the first video's frame rate and size first.
    static func placeAll(_ items: [MediaItem], at playhead: Time, in project: inout Project) {
        if let first = items.first(where: { $0.kind == .video }), track(for: .video, in: project) != nil {
            _ = project.matchFirstVideo(first)
        }
        var ends: [UUID: Time] = [:]
        for item in items {
            guard let trackID = track(for: item.kind, in: project) else { continue }
            var start = playhead
            if let end = ends[trackID], let track = project.track(trackID) {
                let rate = project.settings.frameRate
                let length = max(rate.frame, rate.floor(item.kind == .image || item.kind == .title ? Project.stillDuration : item.duration))
                start = freeStart(on: track, from: end, length: length)
            }
            if let clip = try? project.insert(media: item.id, inTrack: trackID, at: start) {
                for placed in project.linkedClips(of: clip.id) {
                    if let t = project.locate(placed.id)?.track { ends[project.tracks[t].id] = placed.end }
                }
            }
        }
    }

    /// The first place at or after `time` where a clip of this length fits on the track.
    static func freeStart(on track: Track, from time: Time, length: Time) -> Time {
        var start = time
        for clip in track.clips where clip.end > start {
            if clip.start - start >= length { break }
            start = clip.end
        }
        return start
    }

    /// A value that is no number can't be drawn or written to the project file.
    static func isDrawable(_ clip: Clip) -> Bool {
        let t = clip.transform
        return [t.x, t.y, t.scale, t.rotation, clip.opacity, clip.volume].allSatisfy(\.isFinite)
    }

    static func message(_ error: EditError) -> String {
        switch error {
        case .noSuchClip: return "That clip is no longer there."
        case .noSuchTrack: return "That track is no longer there."
        case .noSuchMedia: return "That media is no longer in the project."
        case .wrongTrackKind: return "That doesn't go on this kind of track."
        case .trackLocked: return "The track is locked."
        case .outOfRange: return "That's out of range."
        case .lastTrack: return "A project keeps at least one track of each kind."
        case .noSound: return "This clip has no sound."
        case .noSuchEffect: return "That effect is no longer there."
        case .noSuchMask: return "That mask is no longer there."
        case .linkedClipInTheWay: return "A linked clip is in the way."
        case .notLinkable: return "Only clips at the same place and length, on different tracks, can be linked."
        case .noRoom: return "There's no room to go further that way."
        case .noEditPoint: return "A roll needs a clip that touches the next one."
        case .noMarks: return "Set in and out marks on the timeline first."
        case .notGroupable: return "Choose at least two clips to group."
        case .nothingToPaste: return "There are no clips to paste."
        }
    }

    static func message(_ error: NestError) -> String {
        switch error {
        case .nothingToNest: return "There is nothing to nest."
        case .notACompoundClip: return "That isn't a compound clip."
        case .wouldContainItself: return "A sequence can't be put inside itself."
        case .notSimple: return "Set the compound clip back to normal speed first."
        case .noSuchSequence: return "That nested sequence is no longer there."
        }
    }

    private func encode(_ response: Response) -> String {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(response) else {
            return #"{"ok":false,"error":"The answer couldn't be written."}"#
        }
        return String(decoding: data, as: UTF8.self)
    }
}
