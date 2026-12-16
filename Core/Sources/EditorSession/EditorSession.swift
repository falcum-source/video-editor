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
    /// What `copy` and `cut` put aside, for `paste`.
    private var clipboard: ClipClipboard?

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
        } catch let error as BinError {
            response = Response(ok: false, error: EditorSession.message(error))
        } catch let error as GraphicError {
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
        /// `exportExchange`: which file for another editor.
        var exchangeFormat: ExchangeFormat?
        var name: String?
        /// A sound mood's name (setSoundMood) and a microphone's (setVoiceMic).
        var mood: String?
        var voiceMic: String?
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
        var syncLocked: Bool?
        var by: Int?
        var color: MarkerColor?
        var transition: Transition?
        var settings: ProjectSettings?
        /// Speed ramp keys, for `setSpeedRamp` (none clears the ramp).
        var keys: [SpeedKey]?
        var preset: SpeedRampPreset?
        var reversed: Bool?
        var quality: SlowMotionQuality?
        var dynamicRange: ProjectDynamicRange?
        var toneMapping: HDRToneMapping?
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

        // Groups, the clipboard, bins, transcript edits, scene cuts and graphics.
        /// For `moveClips` and `duplicateClips`: how many tracks of their kind video clips go up and sound clips down.
        var videoTracks: Int?
        var audioTracks: Int?
        /// Project panel items (media items, subclips), bins and smart bins.
        var itemIDs: [UUID]?
        var itemID: UUID?
        var binID: UUID?
        var parentID: UUID?
        var binName: String?
        var label: MediaLabel?
        var rating: Int?
        var flag: MediaFlag?
        var notes: String?
        var filter: MediaFilter?
        var sort: MediaSort?
        var range: TimeRange?
        var ranges: [TimeRange]?
        var names: [String]?
        /// A graphic: one shape of a kind (`insertGraphic`), or the whole content (`setGraphic`; none: a plain title).
        var shapeKind: ShapeKind?
        var graphic: GraphicContent?
        var shapeID: UUID?
        var shapeParameter: GraphicParameter?
        /// Replace with clip: "sourceIn", "sameSourceTime" or "match" (`sourceStart` shows at `time`), and whether
        /// the linked sound follows.
        var alignment: String?
        var linkedSound: Bool?
        /// For `pasteAttributes` and `removeAttributes` (`ClipAttributes`' bits).
        var attributes: ClipAttributes?
        /// Files with several sound tracks: how to place them (`place`), and the stream a clip plays.
        var streams: AudioStreamLayout?
        var audioStream: Int?
        /// `setClipEnabled`, `setClipLabel` (a `ClipLabel` name, none clears it); `renameClip` uses `name`.
        var clipEnabled: Bool?
        /// `trimEdgeAlone`: the left edge (true) or the right.
        var atStart: Bool?
        var clipLabel: String?
        /// The mixer's routing (MixRouting.swift): a submix, where something goes (nil: the master), a send, its
        /// level and pre-fader switch, and a strip ("master", "track" with `trackID`, "submix" with `submixID`).
        var submixID: UUID?
        var output: UUID?
        var sendID: UUID?
        var level: Double?
        var preFader: Bool?
        var strip: String?
        /// A pass of a strip's fader or pan automation, for `setMixAutomation` (`parameter`: "volume" or "pan").
        var points: [AutomationPoint]?
        /// `autoCensor` (AutoCensor.swift): a transcript used for every media file, the clean-up rules, the sound
        /// for every swear word found, the bleep's pitch, the replacement's samples (for reverse and custom), and
        /// whether the censors whose word is gone are removed too.
        var transcript: Transcript?
        var cleanup: CaptionCleanup?
        var censorSound: WordCensor.Sound?
        var pitch: Double?
        var samples: [Double]?
        var removePrevious: Bool?
        /// `autoReframe` (Reframe.swift): the subject's boxes in the clip's media time, and how calm the moves are.
        var subject: [SubjectSample]?
        var smoothness: Double?
        /// For `autoReframe`: the share of the frame's height the subject should fill.
        var zoom: Double?
        /// `highlights` (Highlights.swift): a recording's signals (for `mediaID`), how cues count and highlights are
        /// picked, and what to make of them ("markers", "subclips" or "assemble"; `name` and a crossfade of
        /// `duration` for the last). The transcript, when given, gives the excited words.
        var highlightSignals: HighlightSignals?
        var highlightWeights: HighlightWeights?
        var highlightSettings: HighlightSettings?
        var highlightAction: String?
        /// For `addTemplate`.
        var template: GraphicTemplate?
        var options: TemplateOptions?
        var nest: Bool?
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
        /// The keyframe graph (KeyframeGraphEdits.swift): which keyframed number, the keyframes' timeline times, how
        /// far to move them, the interpolation menu item, a handle's side and end or its speed and influence, a
        /// point of the motion path, its spatial interpolation, and keyframes to copy (`times`) and paste (`target`).
        var keyframed: KeyframedRequest?
        var target: KeyframedRequest?
        var interpolation: String?
        var side: KeyframeHandleSide?
        var handleTime: Time?
        var influence: Double?
        var breakHandles: Bool?
        var point: PointRequest?
        /// For `applyMusicRemix`: the plan worked out and how its joins are crossfaded.
        var plan: MusicRemixPlan?
        var crossfade: MusicRemixCrossfade?
        /// Captions: words heard (on the timeline), how they are cut and look, keeping each caption's look, who
        /// speaks, and translations (in the order of `clipIDs`) with their language (`name`).
        var captionWords: [TranscribedWord]?
        var captionStyle: CaptionStyle?
        /// A ready-made caption look by its id, when `captionStyle` isn't given.
        var captionPreset: String?
        var keepLooks: Bool?
        var speaker: Int?
        var translations: [String]?
        var spatial: SpatialInterpolation?
        /// For `lumetri`: a colour (three numbers 0…1) and the frame's width over its height (with `point`, the place
        /// in the frame from its centre).
        var rgb: [Double]?
        /// Colours sampled in the picture (pickSecondary), each red, green, blue.
        var colors: [[Double]]?
        /// A frame's statistics for Auto (autoTone), in place of measuring `colors`.
        var colorStats: FrameColorStats?
        /// Entries a side of an exported colour table (exportLUT).
        var lutSize: Int?
        var aspect: Double?
        /// For `changeSettings`: the frame's new size (both or neither); the new rate is `frameRate`.
        var width: Int?
        var height: Int?
        /// For `analyze` (Analysis.swift): an analysis to run on the numbers sent.
        var analysis: AnalysisRequest?
    }

    struct AutomationPoint: Decodable {
        var time: Time
        var value: Double
    }

    /// A keyframed number of a clip: `{"kind": "clip", "property": "x"}`, `{"kind": "effect", "id", "parameter"}`,
    /// `{"kind": "mask", "id", "parameter"}` or `{"kind": "lutIntensity"}`.
    struct KeyframedRequest: Decodable {
        var kind: String
        var property: String?
        var id: UUID?
        var parameter: String?

        func resolved() throws -> KeyframedProperty {
            switch kind {
            case "clip":
                guard let p = property.flatMap(ClipProperty.init(rawValue:)) else { throw Unknown.missing }
                return .clip(p)
            case "effect":
                guard let id, let parameter else { throw Unknown.missing }
                return .effect(id, parameter: parameter)
            case "mask":
                guard let id, let p = parameter.flatMap(MaskParameter.init(rawValue:)) else { throw Unknown.missing }
                return .mask(id, p)
            case "lutIntensity":
                return .lutIntensity
            case "color":
                guard let p = parameter.flatMap(ColorParameter.init(rawValue:)) else { throw Unknown.missing }
                return .color(p)
            default:
                throw Unknown.op("keyframed \(kind)")
            }
        }
    }

    struct PointRequest: Decodable { var x: Double; var y: Double }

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
        /// Numbers worked out (`lumetri`).
        var values: [Double]?
        /// An effect or a mask added.
        var effectID: UUID?
        var maskID: UUID?
        var time: Time?
        var file: String?
        /// For `importProject`: what was changed or left out, and the files the project still needs.
        var warnings: [String]?
        var imported: [ImportedFile]?
        /// Clips an edit made or moved, in timeline order; a group, bin or subclip made.
        var clipIDs: [UUID]?
        var itemID: UUID?
        var itemIDs: [UUID]?
        var ranges: [TimeRange]?
        /// What `analyze` found.
        var analysis: AnalysisAnswer?
        /// What `actions` gives: every action of the editor (ActionList.swift), for the Windows app's copy.
        var actions: ActionCatalog?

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
            clipboard = nil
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
                return try project.insert(media: id, inTrack: track, at: time, streams: r.streams).id
            }
        case "move":
            let mode = try placeMode(r.mode)
            out.clipID = try perform("Move") {
                try $0.move(try need(r.clipID), toTrack: try need(r.trackID), start: try need(r.start), mode: mode).id
            }
        case "trimStart":
            try perform("Trim") { _ = try $0.trimStart(try need(r.clipID), to: try need(r.time)) }
        case "trimEdgeAlone":
            try perform("Split edit") { _ = try $0.trimEdgeAlone(try need(r.clipID), atStart: r.atStart ?? true, to: try need(r.time)) }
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
                if let syncLocked = r.syncLocked { project.tracks[index].syncLocked = syncLocked }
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
        // HDR: the project's dynamic range, a clip's tone mapping, and what would be suggested and drawn.
        case "setDynamicRange":
            let range = try need(r.dynamicRange)
            try perform(range.isHDR ? "Make project HDR" : "Make project SDR") { _ = $0.setDynamicRange(range) }
        case "setToneMapping":
            let id = try need(r.clipID)
            try perform("Tone mapping") { try $0.setToneMapping(r.toneMapping, for: id) }
        case "hdrState":
            let suggested: Double
            switch view.suggestedDynamicRange {
            case nil: suggested = 0
            case .sdr: suggested = 1
            case .hlg: suggested = 2
            case .pq: suggested = 3
            }
            let pipeline: Double
            switch view.colorPipeline() {
            case .sdr: pipeline = 0
            case .sdrToneMapped: pipeline = 1
            case .hdr(.hlg): pipeline = 2
            case .hdr(.pq): pipeline = 3
            case .hdr(.sdr): pipeline = 4
            }
            out.values = [suggested, pipeline, view.hasHDRClips ? 1 : 0]
            changes = false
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

        // Audio effects (AudioEffects.swift).
        case "addAudioEffect":
            let id = try need(r.clipID)
            guard let kind = AudioEffectKind(rawValue: try need(r.effectKind)) else { throw EditError.outOfRange }
            out.effectID = try perform("Add audio effect") { try $0.addAudioEffect(kind, to: id).id }
        case "removeAudioEffect":
            let id = try need(r.clipID), effect = try need(r.effectID)
            try perform("Remove audio effect") { try $0.removeAudioEffect(effect, from: id) }
        case "moveAudioEffect":
            let id = try need(r.clipID), effect = try need(r.effectID), index = try need(r.index)
            try perform("Move audio effect") { try $0.moveAudioEffect(effect, in: id, to: index) }
        case "setAudioEffectEnabled":
            let id = try need(r.clipID), effect = try need(r.effectID), on = try need(r.enabled)
            try perform(on ? "Turn on audio effect" : "Turn off audio effect") { try $0.setAudioEffectEnabled(effect, in: id, on) }
        case "setAudioEffectParameter":
            let id = try need(r.clipID), effect = try need(r.effectID), key = try need(r.key), value = try need(r.value)
            try perform("Audio effect setting") { try $0.setAudioEffectParameter(key, of: effect, in: id, to: value, at: r.time) }
        case "setSoundMood":
            let id = try need(r.clipID), effect = try need(r.effectID)
            guard let mood = SoundMood(rawValue: try need(r.mood)) else { throw EditError.outOfRange }
            try perform("Sound mood") { try $0.setSoundMood(mood, of: effect, in: id) }
        case "setVoiceMic":
            let id = try need(r.clipID), effect = try need(r.effectID)
            guard let mic = VoiceMic(rawValue: try need(r.voiceMic)) else { throw EditError.outOfRange }
            try perform("Microphone") { try $0.setVoiceMic(mic, of: effect, in: id) }
        case "setAudioEffectKeyframing":
            let id = try need(r.clipID), effect = try need(r.effectID), key = try need(r.key), on = try need(r.on)
            let time = try need(r.time)
            try perform("Keyframes") { try $0.setAudioEffectKeyframing(on, parameter: key, of: effect, in: id, at: time) }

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

        // Colour keyframes (ColorKeyframes.swift).
        case "setColorValue":
            let id = try need(r.clipID), value = try need(r.value), p = try colorParameter(r.parameter)
            try perform(p.title) { try $0.setColorValue(p, value, of: id, at: r.time) }
        case "setColorKeyframing":
            let id = try need(r.clipID), on = try need(r.on), time = try need(r.time), p = try colorParameter(r.parameter)
            try perform("Keyframes") { try $0.setColorKeyframing(p, on, of: id, at: time) }
        case "setColorKeyframeEasing":
            let id = try need(r.clipID), easing = try need(r.easing), time = try need(r.time), p = try colorParameter(r.parameter)
            try perform("Keyframe easing") { try $0.setColorKeyframeEasing(p, easing, of: id, at: time) }
        case "removeColorKeyframe":
            let id = try need(r.clipID), time = try need(r.time), p = try colorParameter(r.parameter)
            try perform("Remove keyframe") { try $0.removeColorKeyframe(p, of: id, at: time) }
        case "colorAt":
            let id = try need(r.clipID), time = try need(r.time)
            guard let clip = view.clip(id) else { throw EditError.noSuchClip }
            let color = clip.color.at(clip.sourceTime(at: time))
            out.values = ColorParameter.allCases.map { $0.value(in: color) }
            changes = false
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

        // The keyframe graph and the motion path (KeyframeGraphEdits.swift).
        case "moveKeyframes":
            let id = try need(r.clipID), property = try need(r.keyframed).resolved(), times = try need(r.times)
            let offset = r.offset ?? .zero, delta = r.value ?? 0
            try perform("Move keyframes") { _ = try $0.moveKeyframes(property, of: id, at: times, by: offset, valueBy: delta) }
        case "setKeyframeInterpolation":
            let id = try need(r.clipID), property = try need(r.keyframed).resolved(), times = try need(r.times)
            guard let kind = KeyframeInterpolation(rawValue: try need(r.interpolation)) else { throw EditError.outOfRange }
            try perform("Keyframe interpolation") { try $0.setKeyframeInterpolation(kind, property, of: id, at: times) }
        case "setKeyframeHandle":
            let id = try need(r.clipID), property = try need(r.keyframed).resolved(), time = try need(r.time)
            let side = try need(r.side), breaking = r.breakHandles ?? false
            if let handleTime = r.handleTime {
                let value = try need(r.value)
                try perform("Keyframe handle") {
                    try $0.setKeyframeHandle(property, of: id, at: time, side: side, toTime: handleTime, value: value, breakHandles: breaking)
                }
            } else {
                let speed = try need(r.speed), influence = try need(r.influence)
                try perform("Keyframe handle") {
                    try $0.setKeyframeHandle(property, of: id, at: time, side: side, speed: speed, influence: influence, breakHandles: breaking)
                }
            }
        case "copyPasteKeyframes":
            let id = try need(r.clipID), property = try need(r.keyframed).resolved(), times = try need(r.times)
            let target = try (r.target ?? need(r.keyframed)).resolved(), time = try need(r.time)
            try perform("Paste keyframes") { p in
                let board = try p.copyKeyframes(property, of: id, at: times)
                _ = try p.pasteKeyframes(board, into: target, of: id, at: time)
            }
        case "addCaptions":
            let words = try need(r.captionWords)
            let style = r.captionStyle ?? r.captionPreset.flatMap { CaptionStyle.preset(id: $0)?.style } ?? CaptionStyle()
            let lines = Project.timedCaptionLines(words, style: style, frameRate: project.settings.frameRate)
            try perform("Add captions") { _ = try $0.addCaptions(timed: lines, style: style, name: r.name ?? "Captions") }
        case "restyleCaptions":
            let track = try need(r.trackID), style = try need(r.captionStyle)
            try perform("Caption style") { try $0.restyleCaptions(trackID: track, style: style) }
        case "resegmentCaptions":
            let track = try need(r.trackID), style = try need(r.captionStyle)
            try perform("Captions") { try $0.resegmentCaptions(trackID: track, style: style, keepLooks: r.keepLooks ?? true) }
        case "setCaptionSpeaker":
            let id = try need(r.clipID)
            try perform("Speaker") { try $0.setCaptionSpeaker(id, speaker: r.speaker, style: r.captionStyle) }
        case "addTranslatedCaptions":
            let track = try need(r.trackID), ids = try need(r.clipIDs), texts = try need(r.translations)
            var translations: [UUID: String] = [:]
            for (id, text) in zip(ids, texts) { translations[id] = text }
            try perform("Translated captions") {
                _ = try $0.addTranslatedCaptions(from: track, translations: translations, language: r.name ?? "",
                                             style: r.captionStyle ?? CaptionStyle())
            }
        case "applyMusicRemix":
            let id = try need(r.clipID), plan = try need(r.plan)
            try perform("Remix") { _ = try $0.applyMusicRemix(plan, to: id, at: r.time, crossfade: r.crossfade ?? .short) }
        case "setMotionPath":
            let id = try need(r.clipID), on = try need(r.on)
            try perform(on ? "Motion path" : "Remove motion path") { try $0.setMotionPath(on, of: id) }
        case "setSpatialInterpolation":
            let id = try need(r.clipID), kind = try need(r.spatial), times = try need(r.times)
            try perform("Spatial interpolation") { try $0.setSpatialInterpolation(kind, of: id, at: times) }
        case "setMotionPathTangent":
            let id = try need(r.clipID), time = try need(r.time), side = try need(r.side), point = try need(r.point)
            try perform("Motion path tangent") {
                try $0.setMotionPathTangent(of: id, at: time, side: side, to: PathPoint(x: point.x, y: point.y),
                                            breakTangents: r.breakHandles ?? false)
            }
        case "moveMotionPathPoint":
            let id = try need(r.clipID), time = try need(r.time), point = try need(r.point)
            try perform("Move path point") { try $0.moveMotionPathPoint(of: id, at: time, to: PathPoint(x: point.x, y: point.y)) }
        case "setMotionPathRoving":
            let id = try need(r.clipID), on = try need(r.on)
            try perform("Roving") { try $0.setMotionPathRoving(on, of: id, at: r.times) }

        // The Lumetri tone, creative section and vignette on one colour (LumetriTone.swift), for checks.
        case "lumetri":
            let grade = try need(r.grade).active, rgb = try need(r.rgb), point = try need(r.point)
            guard rgb.count == 3 else { throw EditError.outOfRange }
            let c = SIMD3(rgb[0], rgb[1], rgb[2])
            let toned = grade.tone.apply(c), creative = grade.creative.apply(toned)
            let aspect = r.aspect ?? 16.0 / 9
            let strength = grade.vignette.strength(x: point.x, y: point.y, aspect: aspect)
            let vignetted = grade.vignette.apply(creative, x: point.x, y: point.y, aspect: aspect)
            out.values = [toned.x, toned.y, toned.z, creative.x, creative.y, creative.z, strength,
                          vignetted.x, vignetted.y, vignetted.z]
            // The curves and the HSL secondary on the same colour.
            let curved = grade.curves.apply(c)
            out.values! += [curved.x, curved.y, curved.z]
            if let first = grade.secondaries.first {
                // The first one's key, then all of them in order.
                var keyed = c
                for s in grade.secondaries where !s.isIdentity { keyed = s.apply(keyed) }
                out.values! += [first.mask(c), keyed.x, keyed.y, keyed.z]
            }
            changes = false
        // A clip's colour as a table (ColorExport.swift): its numbers, for checks.
        case "exportLUT":
            let id = try need(r.clipID)
            guard let clip = view.clip(id) else { throw EditError.noSuchClip }
            let table = clip.color.lut?.builtInLook?.cube()
            let source = r.time.map { clip.sourceTime(at: $0) }
            let lut = clip.color.exportedLUT(size: r.lutSize ?? 3, lut: table, at: source)
            out.values = lut.values.map(Double.init)
            changes = false

        // Auto in the Basic correction (AutoTone.swift).
        case "autoTone":
            let stats = try r.colorStats ?? FrameColorStats.measure(sampled(try need(r.colors)))
            let t = AutoTone.suggest(stats)
            out.values = [t.exposure, t.contrast, t.whites, t.blacks, t.temperature, t.tint]
                + [stats.shadows, stats.midtones, stats.highlights].flatMap { [$0.x, $0.y, $0.z] }
                + [0.005, 0.1, 0.5, 0.9, 0.995].map { stats.luma(atShare: $0) ?? -1 }
            changes = false
        case "applyAutoTone":
            let id = try need(r.clipID)
            let t = AutoTone.suggest(FrameColorStats.measure(sampled(try need(r.colors))))
            try perform("Auto colour") { try $0.applyAutoTone(t, to: id, at: r.time) }
        case "pickSecondary":
            let samples = sampled(try need(r.colors))
            let base = (try? need(r.grade))?.secondary ?? HSLSecondary()
            if let s = base.picked(from: samples) {
                out.values = [s.hue, s.hueRange, s.saturationLow, s.saturationHigh, s.lumaLow, s.lumaHigh]
            } else {
                out.values = []
            }
            changes = false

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

        // The project as a file for another editor (Exchange/): its text and what it couldn't carry.
        case "exportExchange":
            let result = ExchangeExporter.export(project, format: try need(r.exchangeFormat))
            out.file = String(decoding: result.data, as: UTF8.self)
            out.warnings = result.warnings
            changes = false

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

        // MARK: Groups and several clips at once (Groups.swift)
        case "group":
            let ids = try need(r.clipIDs)
            out.itemID = try perform("Group") { try $0.group(ids) }
        case "ungroup":
            let ids = try need(r.clipIDs)
            try perform("Ungroup") { try $0.ungroup(ids) }
        case "moveClips":
            let ids = try need(r.clipIDs), by = try need(r.offset), mode = try placeMode(r.mode)
            out.clipIDs = try perform("Move") {
                try $0.move(clips: ids, by: by, videoTracks: r.videoTracks ?? 0, audioTracks: r.audioTracks ?? 0, mode: mode)
            }
        case "removeClips":
            let ids = try need(r.clipIDs), ripple = r.ripple ?? false
            try perform(ripple ? "Ripple delete" : "Delete") { try $0.remove(clips: ids, ripple: ripple) }
        case "moveGrouped":
            let id = try need(r.clipID), track = try need(r.trackID), start = try need(r.start), mode = try placeMode(r.mode)
            out.clipID = try perform("Move") { try $0.moveGrouped(id, toTrack: track, start: start, mode: mode).id }
        case "trimGroupStart":
            let id = try need(r.clipID), time = try need(r.time)
            try perform("Trim") { _ = try $0.trimGroupStart(id, to: time) }
        case "trimGroupEnd":
            let id = try need(r.clipID), time = try need(r.time)
            try perform("Trim") { _ = try $0.trimGroupEnd(id, to: time) }

        // MARK: The clipboard (Clipboard.swift): `copy` and `cut` keep the clips for `paste`.
        case "copy":
            clipboard = try view.copy(clips: try need(r.clipIDs))
            changes = false
        case "cut":
            let ids = try need(r.clipIDs), ripple = r.ripple ?? false
            let board = try view.copy(clips: ids)
            try perform("Cut") { try $0.remove(clips: ids, ripple: ripple) }
            clipboard = board
        case "paste":
            guard let board = clipboard else { throw EditError.nothingToPaste }
            let mode = try placeMode(r.mode ?? "overwrite"), time = try need(r.time)
            out.clipIDs = try perform(mode == .ripple ? "Paste insert" : "Paste") {
                try $0.paste(board, at: time, videoTrack: r.videoTrackID, audioTrack: r.audioTrackID, mode: mode)
            }
        case "duplicateClips":
            let ids = try need(r.clipIDs), start = try need(r.start), mode = try placeMode(r.mode ?? "overwrite")
            out.clipIDs = try perform("Duplicate") {
                try $0.duplicate(clips: ids, to: start, videoTracks: r.videoTracks ?? 0, audioTracks: r.audioTracks ?? 0, mode: mode)
            }

        case "pasteAttributes":
            guard let board = clipboard else { throw EditError.nothingToPaste }
            let ids = try need(r.clipIDs), attributes = try need(r.attributes)
            try perform("Paste attributes") { try $0.pasteAttributes(attributes, from: board, to: ids) }
        case "removeAttributes":
            let ids = try need(r.clipIDs), attributes = try need(r.attributes)
            try perform("Remove attributes") { try $0.removeAttributes(attributes, from: ids) }

        // MARK: The Project panel (Bins.swift): the whole project's, so never inside the open nested sequence.
        case "addBin":
            out.itemID = try history.perform("New bin") { try $0.addBin(name: r.name ?? "", in: r.parentID) }
        case "moveBin":
            let id = try need(r.binID)
            try history.perform("Move bin") { try $0.moveBin(id, into: r.parentID) }
        case "removeBin":
            let id = try need(r.binID)
            try history.perform("Delete bin") { try $0.removeBin(id) }
        case "moveToBin":
            let ids = try need(r.itemIDs)
            try history.perform("Move to bin") { try $0.moveToBin(ids, r.binID) }
        case "renamePanelItem":
            let id = try need(r.itemID), name = try need(r.name)
            try history.perform("Rename") { try $0.renamePanelItem(id, to: name) }
        case "setLabel":
            let ids = try need(r.itemIDs)
            try history.perform("Label") { try $0.setLabel(r.label, of: ids) }
        case "setRating":
            let ids = try need(r.itemIDs), stars = try need(r.rating)
            try history.perform("Rating") { try $0.setRating(stars, of: ids) }
        case "setFlag":
            let ids = try need(r.itemIDs), flag = try need(r.flag)
            try history.perform("Flag") { try $0.setFlag(flag, of: ids) }
        case "setNotes":
            let id = try need(r.itemID), notes = try need(r.notes)
            try history.perform("Notes") { try $0.setNotes(notes, of: id) }
        case "makeSubclip":
            let id = try need(r.itemID)
            out.itemID = try history.perform("Make subclip") { try $0.makeSubclip(of: id, range: r.range, name: r.name ?? "", in: r.binID) }
        case "makeSubclips":
            let id = try need(r.mediaID), ranges = try need(r.ranges)
            let made = try history.perform("Make subclips") {
                try $0.makeSubclips(of: id, ranges: ranges, names: r.names ?? [], inNewBin: r.binName)
            }
            out.itemID = made.bin
            out.itemIDs = made.subclips
        case "setSubclipRange":
            let id = try need(r.itemID), range = try need(r.range)
            try history.perform("Subclip range") { try $0.setSubclipRange(id, range) }
        case "removePanelItems":
            let ids = try need(r.itemIDs)
            out.itemIDs = try history.perform("Remove from project") { try $0.removePanelItems(ids).map(\.id) }
        case "addSmartBin":
            let filter = try need(r.filter)
            out.itemID = try history.perform("New smart bin") {
                try $0.addSmartBin(name: r.name ?? "", filter: filter, sort: r.sort ?? MediaSort(), in: r.parentID)
            }
        case "updateSmartBin":
            let id = try need(r.binID), filter = try need(r.filter)
            try history.perform("Smart bin") { try $0.updateSmartBin(id, filter: filter, sort: r.sort) }
        case "removeUnusedMedia":
            out.itemIDs = history.perform("Remove unused media") { $0.removeUnusedMedia().map(\.id) }
        case "insertItem":
            let id = try need(r.itemID), track = try need(r.trackID), time = try need(r.time), mode = try placeMode(r.mode)
            out.clipID = try perform("Add clip") { try $0.insert(item: id, inTrack: track, at: time, mode: mode).id }
        case "sourceEditItem":
            let id = try need(r.itemID), mode = try sourceEditMode(r.mode), fit = r.fitToFill ?? false
            let placed = try perform(fit ? "Fit to fill" : mode.title) {
                try $0.sourceEdit(item: id, marks: r.range, mode: mode, at: r.time ?? .zero, videoTrack: r.videoTrackID,
                                  audioTrack: r.audioTrackID, fitToFill: fit)
            }
            out.clipID = placed.first?.id

        // MARK: Text-based editing, silence removal and scene cuts (TranscriptEdits.swift, SceneDetection.swift)
        case "extractRanges":
            let ranges = try need(r.ranges)
            out.ranges = try perform("Delete words") { try $0.extract(ranges: ranges, tracks: r.trackIDs) }
        case "liftRanges":
            let ranges = try need(r.ranges)
            out.ranges = try perform("Lift words") { try $0.lift(ranges: ranges, tracks: r.trackIDs) }
        case "removeSilences":
            let ranges = try need(r.ranges)
            out.ranges = try perform("Remove silence") { try $0.removeSilences(ranges, tracks: r.trackIDs) }
        case "insertSourceRange":
            let id = try need(r.mediaID), range = try need(r.range), mode = try sourceEditMode(r.mode)
            let placed = try perform(mode.title) {
                try $0.insertSourceRange(media: id, range: range, mode: mode, at: r.time ?? .zero,
                                         videoTrack: r.videoTrackID, audioTrack: r.audioTrackID)
            }
            out.clipID = placed.first?.id
        case "splitAtSceneCuts":
            let id = try need(r.clipID), cuts = try need(r.times)
            out.clipIDs = try perform("Split at scene cuts") { try $0.splitAtSceneCuts(id, cuts: cuts) }
        case "addSceneMarkers":
            let id = try need(r.clipID), cuts = try need(r.times)
            try perform("Scene markers") { _ = try $0.addSceneMarkers(for: id, cuts: cuts, color: r.color ?? .orange) }

        // MARK: Replace with clip (ReplaceClip.swift)
        case "replaceClipMedia":
            let id = try need(r.clipID), media = try need(r.mediaID)
            let alignment: ReplaceAlignment
            switch r.alignment {
            case nil, "sourceIn": alignment = .sourceIn
            case "sameSourceTime": alignment = .sameSourceTime
            case "match": alignment = .match(sourceTime: try need(r.sourceStart), timelineTime: try need(r.time))
            default: throw Unknown.op("alignment \(r.alignment!)")
            }
            out.clipIDs = try perform("Replace with clip") {
                try $0.replaceClipMedia(id, with: media, alignment: alignment, linkedSound: r.linkedSound ?? true)
            }
        case "replaceMediaEverywhere":
            let ids = try need(r.mediaIDs)
            guard ids.count == 2 else { throw Unknown.missing }
            let report = try perform("Replace media") { try $0.replaceMediaEverywhere(ids[0], with: ids[1]) }
            out.clipIDs = report.replaced
            out.itemIDs = report.skipped

        // MARK: Graphics (Graphics.swift)
        // MARK: Enable, name and label (ClipAppearance.swift)
        case "setClipEnabled":
            let id = try need(r.clipID), on = try need(r.clipEnabled)
            try perform(on ? "Enable clip" : "Disable clip") { try $0.setClipEnabled(id, to: on) }
        case "renameClip":
            let id = try need(r.clipID)
            try perform("Rename clip") { try $0.renameClip(id, to: r.name) }
        case "setClipLabel":
            let id = try need(r.clipID)
            let label = try r.clipLabel.map { raw -> ClipLabel in
                guard let l = ClipLabel(rawValue: raw) else { throw EditError.outOfRange }
                return l
            }
            try perform("Label clip") { try $0.setClipLabel(id, to: label) }

        // MARK: Sound tracks of a file (AudioStreams.swift)
        case "setAudioStream":
            let id = try need(r.clipID)
            try perform("Audio track") { try $0.setAudioStream(id, to: r.audioStream) }
        case "mergeAudioStreams":
            let id = try need(r.clipID)
            out.clipID = try perform("Merge audio tracks") { try $0.mergeAudioStreams(id).id }
        case "separateAudioStreams":
            let id = try need(r.clipID)
            out.clipIDs = try perform("Separate audio tracks") { try $0.separateAudioStreams(id).map(\.id) }

        // MARK: Submixes, sends and strip effects (MixRouting.swift)
        case "addSubmix":
            out.itemID = try perform("Add submix") { $0.addSubmix(name: r.name).id }
        case "removeSubmix":
            let id = try need(r.submixID)
            try perform("Remove submix") { try $0.removeSubmix(id) }
        case "renameSubmix":
            let id = try need(r.submixID), name = try need(r.name)
            try perform("Rename submix") { try $0.renameSubmix(id, to: name) }
        case "moveSubmix":
            let id = try need(r.submixID), index = try need(r.index)
            try perform("Move submix") { try $0.moveSubmix(id, to: index) }
        case "setSubmixVolume":
            let id = try need(r.submixID), volume = try need(r.volume)
            try perform("Submix volume") { try $0.setSubmixVolume(id, to: volume) }
        case "setSubmixPan":
            let id = try need(r.submixID), pan = try need(r.pan)
            try perform("Submix pan") { try $0.setSubmixPan(id, to: pan) }
        case "setSubmixMuted":
            let id = try need(r.submixID), muted = try need(r.muted)
            try perform(muted ? "Mute submix" : "Unmute submix") { try $0.setSubmixMuted(id, muted) }
        case "setSubmixSolo":
            let id = try need(r.submixID), solo = try need(r.solo)
            try perform(solo ? "Solo submix" : "Unsolo submix") { try $0.setSubmixSolo(id, solo, exclusive: r.exclusive ?? false) }
        case "setSubmixOutput":
            let id = try need(r.submixID)
            try perform("Submix output") { try $0.setSubmixOutput(id, to: r.output) }
        case "setTrackOutput":
            let id = try need(r.trackID)
            try perform("Track output") { try $0.setTrackOutput(id, to: r.output) }
        case "addSend":
            let track = try need(r.trackID), submix = try need(r.submixID)
            out.itemID = try perform("Add send") {
                try $0.addSend(from: track, to: submix, level: r.level ?? 1, preFader: r.preFader ?? false).id
            }
        case "removeSend":
            let send = try need(r.sendID), track = try need(r.trackID)
            try perform("Remove send") { try $0.removeSend(send, from: track) }
        case "setSendLevel":
            let send = try need(r.sendID), track = try need(r.trackID), level = try need(r.level)
            try perform("Send level") { try $0.setSendLevel(send, of: track, to: level) }
        case "setSendPreFader":
            let send = try need(r.sendID), track = try need(r.trackID), pre = try need(r.preFader)
            try perform("Send pre-fader") { try $0.setSendPreFader(send, of: track, pre) }
        case "addMixEffect":
            let strip = try mixStrip(r)
            guard let kind = AudioEffectKind(rawValue: try need(r.effectKind)) else { throw EditError.outOfRange }
            out.effectID = try perform("Add mix effect") { try $0.addMixEffect(kind, to: strip).id }
        case "removeMixEffect":
            let strip = try mixStrip(r), effect = try need(r.effectID)
            try perform("Remove mix effect") { try $0.removeMixEffect(effect, from: strip) }
        case "moveMixEffect":
            let strip = try mixStrip(r), effect = try need(r.effectID), index = try need(r.index)
            try perform("Move mix effect") { try $0.moveMixEffect(effect, in: strip, to: index) }
        case "setMixEffectEnabled":
            let strip = try mixStrip(r), effect = try need(r.effectID), on = try need(r.enabled)
            try perform(on ? "Turn on mix effect" : "Turn off mix effect") { try $0.setMixEffectEnabled(effect, in: strip, on) }
        case "setMixEffectParameter":
            let strip = try mixStrip(r), effect = try need(r.effectID), key = try need(r.key), value = try need(r.value)
            try perform("Mix effect setting") {
                try $0.setMixEffectParameter(key, of: effect, in: strip, to: value, at: r.time)
            }
        case "setMixEffectKeyframing":
            let strip = try mixStrip(r), effect = try need(r.effectID), key = try need(r.key)
            let on = try need(r.on), time = try need(r.time)
            try perform(on ? "Animate mix effect" : "Stop animating mix effect") {
                try $0.setMixEffectKeyframing(on, parameter: key, of: effect, in: strip, at: time)
            }
        case "setMixEffectKeyframeEasing":
            let strip = try mixStrip(r), effect = try need(r.effectID), key = try need(r.key)
            let easing = try need(r.easing), time = try need(r.time)
            try perform("Mix keyframe easing") {
                try $0.setMixEffectKeyframeEasing(easing, parameter: key, of: effect, in: strip, at: time)
            }
        case "removeMixEffectKeyframe":
            let strip = try mixStrip(r), effect = try need(r.effectID), key = try need(r.key), time = try need(r.time)
            try perform("Remove mix keyframe") { try $0.removeMixEffectKeyframe(parameter: key, of: effect, in: strip, at: time) }
        case "setMixAutomation":
            let strip = try mixStrip(r), parameter = try mixAutomationParameter(r), points = try need(r.points)
            try perform("Mix automation") {
                try $0.setMixAutomation(points.map { ($0.time, $0.value) }, parameter: parameter, strip: strip)
            }
        case "clearMixAutomation":
            let strip = try mixStrip(r), parameter = try mixAutomationParameter(r)
            try perform("Clear mix automation") { try $0.clearMixAutomation(parameter: parameter, strip: strip) }
        case "setMixVoiceMic":
            let strip = try mixStrip(r), effect = try need(r.effectID)
            guard let mic = VoiceMic(rawValue: try need(r.voiceMic)) else { throw EditError.outOfRange }
            try perform("Microphone") { try $0.setMixVoiceMic(mic, of: effect, in: strip) }

        case "closeGaps":
            let id = try need(r.trackID)
            try perform("Close gaps") { try $0.closeGaps(on: id) }
        case "newSequence":
            out.sequenceID = try history.perform("New sequence") { try $0.newSequence(name: r.name ?? "") }
        case "duplicateSequence":
            let id = try need(r.sequenceID)
            out.sequenceID = try history.perform("Duplicate sequence") { try $0.duplicateSequence(id) }
        case "highlights":
            let media = try need(r.mediaID), action = try need(r.highlightAction)
            var signals = try need(r.highlightSignals)
            signals.mediaID = media
            let hits = r.transcript.map { HighlightKeywords.standard.hits(in: $0.words) } ?? []
            let scores = HighlightScorer.score(signals, keywordHits: hits, weights: r.highlightWeights ?? .standard)
            let settings = r.highlightSettings ?? .standard
            func found(_ p: Project) -> [Highlight] {
                HighlightFinder.find(scores, duration: signals.duration, settings: settings, frameRate: p.settings.frameRate)
            }
            switch action {
            case "markers":
                try perform("Add highlight markers") { p in _ = try p.addHighlightMarkers(found(p), mediaID: media) }
            case "subclips":
                out.itemIDs = try history.perform("Make highlight subclips") { p in try p.makeHighlightSubclips(found(p), mediaID: media).subclips }
            case "assemble":
                out.itemID = try history.perform("Assemble highlights") { p in
                    try p.assembleHighlights(found(p), mediaID: media, name: r.name, crossfade: r.duration ?? .zero)
                }
            default: throw Unknown.missing
            }
        case "autoReframe":
            let id = try need(r.clipID), subject = TrackedPath(try need(r.subject).map { TrackSample(time: $0.time, box: $0.box) })
            try perform("Auto reframe") { try $0.autoReframe(id, subject: subject, smoothness: r.smoothness ?? 50, zoom: r.zoom) }
        case "autoCensor":
            let template = try need(r.transcript), sound = try need(r.censorSound), cleanup = r.cleanup ?? CaptionCleanup()
            try perform("Censor words") { p in
                var transcripts: [UUID: Transcript] = [:]
                for item in p.media { var t = template; t.mediaID = item.id; transcripts[item.id] = t }
                var choices: [String: WordCensor.Sound] = [:], replacements: [String: [Int: Data]] = [:]
                for hit in p.censorHits(transcripts, cleanup: cleanup) {
                    choices[hit.id] = sound
                    if let samples = r.samples {
                        let data = WordCensor.encode(samples.map { Float($0) }, reverse: sound == .reverse)
                        replacements[hit.id] = Dictionary(uniqueKeysWithValues: (0..<8).map { ($0, data) })
                    }
                }
                let removing = r.removePrevious == true ? Set(p.previousCensors(transcripts, cleanup: cleanup)) : []
                try p.autoCensor(transcripts, choices: choices, cleanup: cleanup, pitch: r.pitch ?? 1000, level: r.level ?? 1,
                                 replacements: replacements, removing: removing)
            }

        case "addTemplate":
            let template = try need(r.template), time = try need(r.time)
            out.clipIDs = try perform("Add \(template.title.lowercased())") {
                try $0.addTemplate(template, options: r.options, at: time, duration: r.duration, nest: r.nest ?? false)
            }
        case "insertGraphic":
            let track = try need(r.trackID), time = try need(r.time), mode = try placeMode(r.mode)
            let content = try r.graphic ?? GraphicContent.shape(need(r.shapeKind))
            out.clipID = try perform("Add graphic") {
                try $0.insertGraphic(content, name: r.name, inTrack: track, at: time,
                                     duration: r.duration ?? Project.stillDuration, mode: mode).id
            }
        case "setGraphic":
            let id = try need(r.clipID)
            try perform("Edit graphic") { try $0.setGraphic(id, r.graphic) }
        case "setShapeParameter":
            let id = try need(r.clipID), shape = try need(r.shapeID), p = try need(r.shapeParameter), v = try need(r.value)
            try perform("Shape") { try $0.setShapeParameter(p, of: shape, in: id, to: v, at: r.time) }
        case "setShapeKeyframing":
            let id = try need(r.clipID), shape = try need(r.shapeID), p = try need(r.shapeParameter)
            let on = try need(r.on), time = try need(r.time)
            try perform("Keyframes") { try $0.setShapeKeyframing(on, parameter: p, of: shape, in: id, at: time) }
        case "setShapeKeyframeEasing":
            let id = try need(r.clipID), shape = try need(r.shapeID), p = try need(r.shapeParameter)
            let easing = try need(r.easing), time = try need(r.time)
            try perform("Keyframe easing") { try $0.setShapeKeyframeEasing(easing, p, of: shape, in: id, at: time) }
        case "removeShapeKeyframe":
            let id = try need(r.clipID), shape = try need(r.shapeID), p = try need(r.shapeParameter), time = try need(r.time)
            try perform("Remove keyframe") { try $0.removeShapeKeyframe(p, of: shape, in: id, at: time) }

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
        case "actions":
            out.actions = .standard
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

    /// One box of a followed subject, as `autoReframe` takes it.
    struct SubjectSample: Decodable {
        var time: Time
        var box: PictureBox
    }

    private func need<T>(_ value: T?) throws -> T {
        guard let value else { throw Unknown.missing }
        return value
    }

    /// The mixer strip a request names.
    private func mixStrip(_ r: Request) throws -> MixStrip {
        switch r.strip {
        case "master": return .master
        case "track": return .track(try need(r.trackID))
        case "submix": return .submix(try need(r.submixID))
        default: throw Unknown.missing
        }
    }

    private func mixAutomationParameter(_ r: Request) throws -> MixAutomationParameter {
        let name = try need(r.parameter)
        guard let parameter = MixAutomationParameter(rawValue: name) else { throw Unknown.op("parameter \(name)") }
        return parameter
    }

    private func clipProperty(_ name: String?) throws -> ClipProperty {
        let name = try need(name)
        guard let property = ClipProperty(rawValue: name) else { throw Unknown.op("property \(name)") }
        return property
    }

    /// Colours given as lists of red, green, blue (missing channels 0).
    private func sampled(_ colors: [[Double]]) -> [SIMD3<Double>] {
        colors.map { SIMD3($0.count > 0 ? $0[0] : 0, $0.count > 1 ? $0[1] : 0, $0.count > 2 ? $0[2] : 0) }
    }

    private func colorParameter(_ name: String?) throws -> ColorParameter {
        let name = try need(name)
        guard let parameter = ColorParameter(rawValue: name) else { throw Unknown.op("parameter \(name)") }
        return parameter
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
        case .syncLockedClipInTheWay: return "A clip on a sync-locked track is in the way."
        case .notLinkable: return "Only clips at the same place and length, on different tracks, can be linked."
        case .noRoom: return "There's no room to go further that way."
        case .noEditPoint: return "A roll needs a clip that touches the next one."
        case .noMarks: return "Set in and out marks on the timeline first."
        case .notGroupable: return "Choose at least two clips to group."
        case .nothingToPaste: return "There are no clips to paste."
        }
    }

    static func message(_ error: BinError) -> String {
        switch error {
        case .noSuchBin: return "That bin is no longer there."
        case .noSuchItem: return "That item is no longer in the project."
        case .wouldContainItself: return "A bin can't go inside itself."
        case .inUse: return "That media is used on a timeline."
        case .sequenceOpen: return "Close the sequence before taking it out."
        }
    }

    static func message(_ error: GraphicError) -> String {
        switch error {
        case .notAGraphic: return "That clip isn't a graphic."
        case .noSuchShape: return "That shape is no longer there."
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
