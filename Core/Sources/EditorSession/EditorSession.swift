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

    public init() {}

    public var project: Project { history.project }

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
    }

    struct State: Encodable {
        var project: Project
        var canUndo: Bool
        var canRedo: Bool
        var undoName: String?
        var redoName: String?
        var dragging: Bool
    }

    struct Response: Encodable {
        var id: Int?
        var ok: Bool
        var error: String?
        var state: State?
        /// What an edit made or found: a new clip, a snapped time, a project file's text.
        var clipID: UUID?
        var time: Time?
        var file: String?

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
        case "open":
            history = History(try ProjectFile.decode(Data(try need(r.file).utf8)))
            dragging = false
        case "save":
            out.file = String(decoding: try ProjectFile.encode(project), as: UTF8.self)
            changes = false
        case "rename":
            let name = try need(r.name).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw EditError.outOfRange }
            history.perform("Rename") { $0.name = name }

        case "addMedia":
            let items = try need(r.media)
            let place = r.time
            history.perform("Add media") { project in
                project.media.append(contentsOf: items)
                guard let playhead = place else { return }
                EditorSession.placeAll(items, at: playhead, in: &project)
            }
        case "place":
            let id = try need(r.mediaID)
            let time = try need(r.time)
            out.clipID = try history.perform("Add clip") { project -> UUID in
                guard let item = project.mediaItem(id) else { throw EditError.noSuchMedia }
                guard let track = EditorSession.track(for: item.kind, in: project) else { throw EditError.trackLocked }
                _ = project.matchFirstVideo(item)
                return try project.insert(media: id, inTrack: track, at: time).id
            }
        case "move":
            let mode = try placeMode(r.mode)
            out.clipID = try history.perform("Move") {
                try $0.move(try need(r.clipID), toTrack: try need(r.trackID), start: try need(r.start), mode: mode).id
            }
        case "trimStart":
            try history.perform("Trim") { _ = try $0.trimStart(try need(r.clipID), to: try need(r.time)) }
        case "trimEnd":
            try history.perform("Trim") { _ = try $0.trimEnd(try need(r.clipID), to: try need(r.time), ripple: r.ripple ?? false) }
        case "split":
            let cut = project.settings.frameRate.snap(try need(r.time))
            if let id = r.clipID, let clip = project.clip(id), cut > clip.start, cut < clip.end {
                out.clipID = try history.perform("Split") { try $0.split(id, at: cut).right }
            } else {
                history.perform("Split") { $0.splitAll(at: cut) }
            }
        case "remove":
            let ripple = r.ripple ?? false
            try history.perform(ripple ? "Ripple delete" : "Delete") { try $0.remove(try need(r.clipID), ripple: ripple) }
        case "duplicate":
            out.clipID = try history.perform("Duplicate") { try $0.duplicate(try need(r.clipID)).id }
        case "detachAudio":
            out.clipID = try history.perform("Detach audio") { try $0.detachAudio(try need(r.clipID)).id }
        case "unlink":
            try history.perform("Unlink") { try $0.unlink(try need(r.clipID)) }
        case "setSpeed":
            let speed = try need(r.speed)
            guard speed.isFinite else { throw EditError.outOfRange }
            try history.perform("Change speed") { _ = try $0.setSpeed(try need(r.clipID), speed) }
        case "setClip":
            // Volume, opacity, fades, transform, colour… of one clip: the core keeps what isn't changed this way
            // (its place, length, links, effects) as it was and keeps the values in range.
            let new = try need(r.clip)
            try history.perform(r.name ?? "Adjust") { project in
                try project.adjust(new.id) { $0 = new }
                guard let clip = project.clip(new.id), EditorSession.isDrawable(clip) else { throw EditError.outOfRange }
            }
        case "setTransition":
            try history.perform(r.transition == nil ? "Remove transition" : "Transition") {
                try $0.setTransition(try need(r.clipID), r.transition)
            }

        case "addTrack":
            let kind = try need(r.kind)
            history.perform(kind == .video ? "Add video track" : "Add audio track") { _ = $0.addTrack(kind) }
        case "removeTrack":
            try history.perform("Remove track") { try $0.removeTrack(try need(r.trackID)) }
        case "moveTrack":
            try history.perform("Move track") { try $0.moveTrack(try need(r.trackID), by: try need(r.by)) }
        case "setTrack":
            let id = try need(r.trackID)
            guard let index = project.tracks.firstIndex(where: { $0.id == id }) else { throw EditError.noSuchTrack }
            history.perform("Track") { project in
                if let muted = r.muted { project.tracks[index].muted = muted }
                if let hidden = r.hidden { project.tracks[index].hidden = hidden }
                if let locked = r.locked { project.tracks[index].locked = locked }
                if let name = r.name, !name.isEmpty { project.tracks[index].name = name }
            }

        case "addMarker":
            let time = project.settings.frameRate.snap(try need(r.time))
            history.perform("Add marker") { _ = $0.addMarker(at: time, name: r.name ?? "", color: r.color ?? .blue) }
        case "updateMarker":
            let id = try need(r.markerID)
            history.perform("Marker") { project in
                project.updateMarker(id) { marker in
                    if let name = r.name { marker.name = name }
                    if let color = r.color { marker.color = color }
                    if let time = r.time { marker.time = time }
                }
            }
        case "removeMarker":
            let id = try need(r.markerID)
            history.perform("Delete marker") { $0.removeMarker(id) }


        // Time remapping (TimeRemap.swift).
        case "setSpeedRamp":
            let keys = try need(r.keys)
            try history.perform(keys.isEmpty ? "Remove speed ramp" : "Speed ramp") { _ = try $0.setSpeedRamp(try need(r.clipID), keys) }
        case "clearSpeedRamp":
            try history.perform("Remove speed ramp") { _ = try $0.clearSpeedRamp(try need(r.clipID)) }
        case "speedRampPreset":
            let preset = try need(r.preset)
            try history.perform(preset.title) { _ = try $0.applySpeedRampPreset(preset, to: try need(r.clipID), at: r.time) }
        case "setReversed":
            let on = try need(r.reversed)
            try history.perform(on ? "Reverse" : "Play forwards") { _ = try $0.setReversed(try need(r.clipID), on) }
        case "setSlowMotionQuality":
            let quality = try need(r.quality)
            try history.perform("Slow motion") { try $0.setSlowMotionQuality(try need(r.clipID), quality) }
        case "freezeFrame":
            let time = try need(r.time), duration = try need(r.duration)
            out.clipID = try history.perform("Freeze frame") { try $0.freezeFrame(at: time, duration: duration, in: r.clipID).id }

        // Trim tools (TrimTools.swift).
        case "roll":
            try history.perform("Roll edit") { _ = try $0.roll(try need(r.clipID), to: try need(r.time)) }
        case "slip":
            let id = try need(r.clipID)
            if let offset = r.offset {
                try history.perform("Slip") { _ = try $0.slip(id, by: offset) }
            } else {
                let sourceStart = try need(r.sourceStart)
                try history.perform("Slip") { _ = try $0.slip(id, toSourceStart: sourceStart) }
            }
        case "slide":
            let id = try need(r.clipID)
            if let offset = r.offset {
                try history.perform("Slide") { _ = try $0.slide(id, by: offset) }
            } else {
                let start = try need(r.start)
                try history.perform("Slide") { _ = try $0.slide(id, toStart: start) }
            }
        case "rippleTrimStart":
            try history.perform("Ripple trim") { _ = try $0.rippleTrimStart(try need(r.clipID), to: try need(r.time)) }
        case "rippleTrimEnd":
            try history.perform("Ripple trim") { _ = try $0.rippleTrimEnd(try need(r.clipID), to: try need(r.time)) }

        // In and out marks, lift, extract and three-point edits (Marks.swift).
        case "setInPoint":
            history.perform("Mark in") { $0.setInPoint(r.time) }
        case "setOutPoint":
            history.perform("Mark out") { $0.setOutPoint(r.time) }
        case "clearInOut":
            history.perform("Clear in and out") { $0.clearInOut() }
        case "markClip":
            try history.perform("Mark clip") { try $0.markClip(try need(r.clipID)) }
        case "lift":
            try history.perform("Lift") { _ = try $0.lift(tracks: r.trackIDs) }
        case "extract":
            try history.perform("Extract") { _ = try $0.extract(tracks: r.trackIDs) }
        case "setSourceIn":
            try history.perform("Mark source in") { try $0.setSourceIn(try need(r.mediaID), r.time) }
        case "setSourceOut":
            try history.perform("Mark source out") { try $0.setSourceOut(try need(r.mediaID), r.time) }
        case "clearSourceMarks":
            let id = try need(r.mediaID)
            history.perform("Clear source marks") { $0.clearSourceMarks(id) }
        case "sourceEdit":
            // Insert, overwrite or fit to fill. An empty project takes the video's rate and size first, as when
            // media is placed.
            let id = try need(r.mediaID)
            let mode = try sourceEditMode(r.mode)
            let fit = r.fitToFill ?? false
            let playhead = r.time ?? .zero
            out.clipID = try history.perform(fit ? "Fit to fill" : mode.title) { project -> UUID? in
                if let item = project.mediaItem(id) { _ = project.matchFirstVideo(item) }
                return try project.sourceEdit(media: id, mode: mode, at: playhead, videoTrack: r.videoTrackID,
                                              audioTrack: r.audioTrackID, fitToFill: fit).first?.id
            }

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
            let points = project.snapPoints(ignoring: r.clipID, extra: r.extra ?? [])
            out.time = Project.snap(try need(r.time), to: points, tolerance: try need(r.tolerance))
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
        if changes {
            out.state = State(project: project, canUndo: history.canUndo, canRedo: history.canRedo,
                              undoName: history.undoName, redoName: history.redoName, dragging: dragging)
        }
        return out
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
