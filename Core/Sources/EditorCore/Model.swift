import Foundation

public enum MediaKind: String, Codable, Sendable {
    case video, audio, image
    /// Text drawn by the app (a title): no file, and its words are on the clip (`Clip.title`).
    case title
    /// An adjustment layer: no file and no picture of its own. Its effects, colour, masks, opacity and blend mode
    /// apply to everything drawn under it (Adjustment.swift).
    case adjustment
    /// A nested sequence (compound clip): the media item's id is the id of a `NestedSequence` in
    /// `Project.nested`, and its duration that sequence's length (Nesting.swift).
    case sequence
}

/// A file brought into a project. Clips point at it; the file itself is never changed.
public struct MediaItem: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var name: String
    public var kind: MediaKind
    /// The file's name inside the project's media folder.
    public var fileName: String
    /// Zero for a picture (it can be shown for any length).
    public var duration: Time
    public var width: Int
    public var height: Int
    public var frameRate: FrameRate?
    public var hasAudio: Bool
    /// For a moving picture (an animated GIF, APNG or WebP): its frames' timing. nil for a still picture and
    /// everything else (StillAnimation.swift). Optional, so older files decode without it.
    public var animation: StillAnimation? = nil
    /// For music (a sound or a video's sound): the beats found in it, in its own time (BeatDetection.swift). nil
    /// until detected. Optional, so older files decode without it.
    public var beats: BeatGrid? = nil

    /// For a video: its transfer function and primaries, read at import (HDR.swift). nil for everything else and
    /// for videos brought in before HDR was read (taken as SDR). Optional, so older files decode without it.
    public var color: MediaColorInfo? = nil

    /// For a video or sound file: each of its sound tracks, in the file's order (AudioStreams.swift). nil for files
    /// brought in before they were noted (they count as one stream, the first track). Optional, so older files
    /// decode without it.
    public var audioStreams: [MediaAudioStream]? = nil

    public init(id: UUID = UUID(), name: String, kind: MediaKind, fileName: String, duration: Time,
                width: Int = 0, height: Int = 0, frameRate: FrameRate? = nil, hasAudio: Bool = false) {
        self.id = id; self.name = name; self.kind = kind; self.fileName = fileName; self.duration = duration
        self.width = width; self.height = height; self.frameRate = frameRate; self.hasAudio = hasAudio
    }
}

/// How a clip's picture is sized to the project's frame before its own scale is applied.
public enum FitMode: String, Codable, CaseIterable, Sendable {
    /// The whole picture inside the frame, with bars where the shapes differ.
    case fit
    /// The frame covered, the picture's edges cut off where the shapes differ.
    case fill
    /// Pulled to the frame's shape exactly, so the picture is squashed or stretched.
    case stretch
    /// One pixel of the file is one pixel of the project's frame (a small picture stays small).
    case original

    public var title: String {
        switch self {
        case .fit: return "Fit"
        case .fill: return "Fill"
        case .stretch: return "Stretch"
        case .original: return "Original size"
        }
    }
}

/// Where a clip's picture sits in the frame. Position is in frame widths/heights from the centre; scale 1 is the
/// picture sized by `fit` (by default the whole picture inside the frame).
public struct ClipTransform: Hashable, Codable, Sendable {
    public var x: Double = 0
    public var y: Double = 0
    public var scale: Double = 1
    /// Degrees, clockwise.
    public var rotation: Double = 0
    /// How the picture is sized to the frame before `scale`.
    public var fit: FitMode = .fit

    public init(x: Double = 0, y: Double = 0, scale: Double = 1, rotation: Double = 0, fit: FitMode = .fit) {
        self.x = x; self.y = y; self.scale = scale; self.rotation = rotation; self.fit = fit
    }
    public static let identity = ClipTransform()

    private enum CodingKeys: String, CodingKey { case x, y, scale, rotation, fit }

    // Projects saved before fit modes existed open with `.fit`, which is how they were drawn.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        x = try c.decode(Double.self, forKey: .x)
        y = try c.decode(Double.self, forKey: .y)
        scale = try c.decode(Double.self, forKey: .scale)
        rotation = try c.decode(Double.self, forKey: .rotation)
        fit = try c.decodeIfPresent(FitMode.self, forKey: .fit) ?? .fit
    }
}

/// A piece of a media file placed on a track. A video placed on a video track gets its sound as a clip of its own on
/// an audio track, linked to the picture (`linkID`, see Links.swift); a video clip without such a partner (an old
/// project, or one placed with `linkSound: false`) plays its own sound.
public struct Clip: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var mediaID: UUID
    /// Where it starts on the timeline.
    public var start: Time
    /// Its length on the timeline.
    public var duration: Time
    /// Where in the media file it starts.
    public var sourceStart: Time
    public var speed: Double
    public var volume: Double
    public var muted: Bool
    public var opacity: Double
    public var transform: ClipTransform
    /// How long the picture (from and to black) and the sound (from and to silence) take to come in and go out.
    /// Together never longer than the clip.
    public var fadeIn: Time
    public var fadeOut: Time
    public var color: ColorAdjustment
    /// How this clip takes over from the clip right before it on its track (only when the two touch).
    public var transitionIn: Transition?
    /// The words and their look, for a title clip.
    public var title: TitleContent?
    /// Effects on the picture, applied in order before the transform.
    public var effects: [Effect]
    /// Animation of the clip's own settings.
    public var keyframes: ClipKeyframes
    /// How its picture mixes with the tracks under it.
    public var blendMode: BlendMode = .normal
    /// Shapes that cut out part of its picture, in the clip's own picture (see `Mask`).
    public var masks: [Mask] = []
    /// Effects on the sound, applied in order. Only on clips with sound (`Project.hasSound`).
    public var audioEffects: [AudioEffect]
    /// Clips with the same link id are one link group (normally a video's picture and its sound): edits that move,
    /// trim, cut, remove, copy or change the speed of one do the same to all of them, so they always share their
    /// place and length. nil: not linked.
    public var linkID: UUID? = nil
    /// Speed that changes over the clip (see TimeRemap.swift); nil: it plays at `speed` throughout.
    public var speedRamp: [SpeedKey]? = nil
    /// Plays its piece of the media backwards (`sourceStart` is still the piece's earliest moment).
    public var reversed: Bool = false
    /// A still of one frame of its media (at `sourceStart`) for its whole length, with no sound.
    public var freeze: Bool = false
    /// How it is drawn where it plays slower than its media's frames.
    public var slowMotionQuality: SlowMotionQuality = .frameSampling
    /// For a clip of a multicam sequence: the angle it shows (an index into its `MulticamInfo.angles`).
    /// nil for every other clip (Multicam.swift).
    public var multicamAngle: Int? = nil
    /// Steadies the picture before its transform (Stabilize.swift); nil: not stabilised.
    public var stabilization: Stabilization? = nil
    /// For a graphic (a title clip drawn as shapes, Graphics.swift): its shapes, drawn under the title's words.
    /// nil for every other clip.
    public var graphic: GraphicContent? = nil
    /// For a clip of HDR video: how it is brought down to SDR (HDR.swift). nil: `.automatic`.
    public var toneMapping: HDRToneMapping? = nil
    /// Clips with the same group id are one group (as Premiere's Group, ⌘G): selecting, moving, trimming the
    /// group's outer edges, deleting and copying one acts on all of them (Groups.swift). Unlike a link, the clips of
    /// a group may be anywhere. nil: not grouped; a group id that only one clip has counts as none.
    public var groupID: UUID? = nil
    /// Which sound track of its media it plays, for media with several (AudioStreams.swift): nil the first (as
    /// before streams existed), `Clip.allAudioStreams` all of them mixed.
    public var audioStream: Int? = nil
    public var censors: [WordCensor]? = nil
    /// Switched off (Premiere's Disable Clip, Shift+E): it stays where it is, with its length, but isn't drawn, heard
    /// or exported (ClipAppearance.swift).
    public var isEnabled: Bool = true
    /// A name of its own to show on the timeline instead of its media's name; nil: the media's.
    public var name: String? = nil
    /// A colour to tell clips apart on the timeline (Premiere's label); nil: none.
    public var label: ClipLabel? = nil

    public init(id: UUID = UUID(), mediaID: UUID, start: Time, duration: Time, sourceStart: Time = .zero,
                speed: Double = 1, volume: Double = 1, muted: Bool = false, opacity: Double = 1,
                transform: ClipTransform = .identity, fadeIn: Time = .zero, fadeOut: Time = .zero,
                color: ColorAdjustment = .identity, transitionIn: Transition? = nil, title: TitleContent? = nil,
                effects: [Effect] = [], keyframes: ClipKeyframes = .none, audioEffects: [AudioEffect] = [],
                linkID: UUID? = nil) {
        self.id = id; self.mediaID = mediaID; self.start = start; self.duration = duration
        self.sourceStart = sourceStart; self.speed = speed; self.volume = volume; self.muted = muted
        self.opacity = opacity; self.transform = transform; self.fadeIn = fadeIn; self.fadeOut = fadeOut
        self.color = color; self.transitionIn = transitionIn; self.title = title
        self.effects = effects; self.keyframes = keyframes
        self.audioEffects = audioEffects
        self.linkID = linkID
    }

    // Projects saved before fades, colour, transitions, titles, effects and keyframes existed open with none of them.
    private enum CodingKeys: String, CodingKey {
        case id, mediaID, start, duration, sourceStart, speed, volume, muted, opacity, transform
        case fadeIn, fadeOut, color, transitionIn, title, effects, keyframes
        case blendMode, masks
        case audioEffects
        case linkID
        case speedRamp, reversed, freeze, slowMotionQuality
        case multicamAngle
        case stabilization
        case graphic
        case toneMapping
        case groupID
        case audioStream, censors
        case isEnabled = "enabled", name, label
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        mediaID = try c.decode(UUID.self, forKey: .mediaID)
        start = try c.decode(Time.self, forKey: .start)
        duration = try c.decode(Time.self, forKey: .duration)
        sourceStart = try c.decode(Time.self, forKey: .sourceStart)
        speed = try c.decode(Double.self, forKey: .speed)
        volume = try c.decode(Double.self, forKey: .volume)
        muted = try c.decode(Bool.self, forKey: .muted)
        opacity = try c.decode(Double.self, forKey: .opacity)
        transform = try c.decode(ClipTransform.self, forKey: .transform)
        fadeIn = try c.decodeIfPresent(Time.self, forKey: .fadeIn) ?? .zero
        fadeOut = try c.decodeIfPresent(Time.self, forKey: .fadeOut) ?? .zero
        color = try c.decodeIfPresent(ColorAdjustment.self, forKey: .color) ?? .identity
        transitionIn = try c.decodeIfPresent(Transition.self, forKey: .transitionIn)
        title = try c.decodeIfPresent(TitleContent.self, forKey: .title)
        effects = try c.decodeIfPresent([Effect].self, forKey: .effects) ?? []
        keyframes = try c.decodeIfPresent(ClipKeyframes.self, forKey: .keyframes) ?? .none
        blendMode = try c.decodeIfPresent(BlendMode.self, forKey: .blendMode) ?? .normal
        masks = try c.decodeIfPresent([Mask].self, forKey: .masks) ?? []
        audioEffects = try c.decodeIfPresent([AudioEffect].self, forKey: .audioEffects) ?? []
        linkID = try c.decodeIfPresent(UUID.self, forKey: .linkID)
        speedRamp = try c.decodeIfPresent([SpeedKey].self, forKey: .speedRamp)
        reversed = try c.decodeIfPresent(Bool.self, forKey: .reversed) ?? false
        freeze = try c.decodeIfPresent(Bool.self, forKey: .freeze) ?? false
        slowMotionQuality = try c.decodeIfPresent(SlowMotionQuality.self, forKey: .slowMotionQuality) ?? .frameSampling
        multicamAngle = try c.decodeIfPresent(Int.self, forKey: .multicamAngle)
        stabilization = try c.decodeIfPresent(Stabilization.self, forKey: .stabilization)
        graphic = try c.decodeIfPresent(GraphicContent.self, forKey: .graphic)
        toneMapping = try c.decodeIfPresent(HDRToneMapping.self, forKey: .toneMapping)
        groupID = try c.decodeIfPresent(UUID.self, forKey: .groupID)
        audioStream = try c.decodeIfPresent(Int.self, forKey: .audioStream)
        censors = try c.decodeIfPresent([WordCensor].self, forKey: .censors)
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        name = try c.decodeIfPresent(String.self, forKey: .name)
        // A label this version doesn't know is dropped rather than making the project unreadable.
        label = (try? c.decodeIfPresent(String.self, forKey: .label)).flatMap(ClipLabel.init(rawValue:))
    }

    public var end: Time { start + duration }
    public var range: TimeRange { TimeRange(start: start, duration: duration) }
    /// How much of the media file it plays (with its speed ramp; none for a freeze frame).
    public var sourceDuration: Time { isRemapped ? sourceOffset(atClipTime: duration) : duration.scaled(by: speed) }
    public var sourceRange: TimeRange { TimeRange(start: sourceStart, duration: sourceDuration) }

    /// The moment in the media file shown at a timeline time inside the clip (ramps, reverse and freeze frames
    /// included, see TimeRemap.swift).
    public func sourceTime(at time: Time) -> Time {
        isRemapped ? remappedSourceTime(at: time) : sourceStart + (time - start).scaled(by: speed)
    }
}

public enum TrackKind: String, Codable, Sendable { case video, audio }

/// A row of clips that never overlap, kept in time order.
public struct Track: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var kind: TrackKind
    public var name: String
    public var clips: [Clip]
    public var muted: Bool
    /// A hidden video track isn't drawn (its sound still plays unless muted).
    public var hidden: Bool
    public var locked: Bool
    /// The track's fader, its pan (−1 left … 1 right) and solo (Mixer.swift).
    public var volume: Double = 1
    public var pan: Double = 0
    public var solo: Bool = false
    /// Sync lock (as Premiere's): a ripple edit on other tracks (insert, ripple delete, extract, ripple trim, close
    /// gaps) moves this track's later clips too, so it stays in sync. Off unless turned on; older files: off, and
    /// it is only written when on, so a project that never uses it saves as before.
    public var syncLocked: Bool = false

    public init(id: UUID = UUID(), kind: TrackKind, name: String, clips: [Clip] = [], muted: Bool = false,
                hidden: Bool = false, locked: Bool = false) {
        self.id = id; self.kind = kind; self.name = name; self.clips = clips
        self.muted = muted; self.hidden = hidden; self.locked = locked
    }

    private enum CodingKeys: String, CodingKey { case id, kind, name, clips, muted, hidden, locked, volume, pan, solo, syncLocked }

    // Tracks saved before the mixer open at full volume, centred, not soloed.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = try c.decode(TrackKind.self, forKey: .kind)
        name = try c.decode(String.self, forKey: .name)
        clips = try c.decode([Clip].self, forKey: .clips)
        muted = try c.decode(Bool.self, forKey: .muted)
        hidden = try c.decode(Bool.self, forKey: .hidden)
        locked = try c.decode(Bool.self, forKey: .locked)
        volume = try c.decodeIfPresent(Double.self, forKey: .volume) ?? 1
        pan = try c.decodeIfPresent(Double.self, forKey: .pan) ?? 0
        solo = try c.decodeIfPresent(Bool.self, forKey: .solo) ?? false
        syncLocked = try c.decodeIfPresent(Bool.self, forKey: .syncLocked) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encode(name, forKey: .name)
        try c.encode(clips, forKey: .clips)
        try c.encode(muted, forKey: .muted)
        try c.encode(hidden, forKey: .hidden)
        try c.encode(locked, forKey: .locked)
        try c.encode(volume, forKey: .volume)
        try c.encode(pan, forKey: .pan)
        try c.encode(solo, forKey: .solo)
        if syncLocked { try c.encode(syncLocked, forKey: .syncLocked) }
    }

    public var end: Time { clips.last?.end ?? .zero }
    public func clip(at time: Time) -> Clip? { clips.first { $0.range.contains(time) } }
}

public struct ProjectSettings: Hashable, Codable, Sendable {
    public static let defaultWidth = 1920, defaultHeight = 1080

    public var width: Int
    public var height: Int
    public var frameRate: FrameRate
    /// False while the size is only the default one nobody picked: the first video put in the empty project then
    /// gives it its own size (`Project.matchFirstVideo`). Older project files count as chosen.
    public var sizeChosen: Bool
    /// How new clips are sized to the frame when they are placed.
    public var defaultFit: FitMode
    /// What the picture is drawn and exported in (HDR.swift). Older files: SDR.
    public var dynamicRange: ProjectDynamicRange = .sdr
    /// False until the user picks the dynamic range: until then an HDR first video makes the engine suggest HDR
    /// (`Project.suggestedDynamicRange`).
    public var dynamicRangeChosen: Bool = false
    /// How a file with several sound tracks is placed (AudioStreams.swift). Older files: each on its own.
    public var audioStreamLayout: AudioStreamLayout = .separate

    /// `sizeChosen` left out: chosen unless the size is the default 1920 × 1080, which the first video may change.
    public init(width: Int = ProjectSettings.defaultWidth, height: Int = ProjectSettings.defaultHeight,
                frameRate: FrameRate = .fps30, sizeChosen: Bool? = nil, defaultFit: FitMode = .fit) {
        self.width = width; self.height = height; self.frameRate = frameRate
        self.sizeChosen = sizeChosen ?? (width != ProjectSettings.defaultWidth || height != ProjectSettings.defaultHeight)
        self.defaultFit = defaultFit
    }

    private enum CodingKeys: String, CodingKey {
        case width, height, frameRate, sizeChosen, defaultFit, dynamicRange, dynamicRangeChosen
        case audioStreamLayout
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        width = try c.decode(Int.self, forKey: .width)
        height = try c.decode(Int.self, forKey: .height)
        frameRate = try c.decode(FrameRate.self, forKey: .frameRate)
        sizeChosen = try c.decodeIfPresent(Bool.self, forKey: .sizeChosen) ?? true
        defaultFit = try c.decodeIfPresent(FitMode.self, forKey: .defaultFit) ?? .fit
        dynamicRange = try c.decodeIfPresent(ProjectDynamicRange.self, forKey: .dynamicRange) ?? .sdr
        dynamicRangeChosen = try c.decodeIfPresent(Bool.self, forKey: .dynamicRangeChosen) ?? false
        audioStreamLayout = try c.decodeIfPresent(AudioStreamLayout.self, forKey: .audioStreamLayout) ?? .separate
    }

    // The HDR keys are written only when set, so an SDR project's file is as it was (and as the Windows app writes).
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(width, forKey: .width)
        try c.encode(height, forKey: .height)
        try c.encode(frameRate, forKey: .frameRate)
        try c.encode(sizeChosen, forKey: .sizeChosen)
        try c.encode(defaultFit, forKey: .defaultFit)
        if dynamicRange != .sdr { try c.encode(dynamicRange, forKey: .dynamicRange) }
        if dynamicRangeChosen { try c.encode(dynamicRangeChosen, forKey: .dynamicRangeChosen) }
        if audioStreamLayout != .separate { try c.encode(audioStreamLayout, forKey: .audioStreamLayout) }
    }
}

public struct Project: Identifiable, Hashable, Codable, Sendable {
    public static let currentFormat = 1

    public var format: Int
    public var id: UUID
    public var name: String
    public var settings: ProjectSettings
    public var media: [MediaItem]
    /// Video tracks first, the lowest layer first (a later video track is drawn over an earlier one), then audio tracks.
    public var tracks: [Track]
    /// Named points on the timeline, in time order.
    public var markers: [Marker]
    /// The timeline's in and out marks, on frames; nil when not set (Marks.swift).
    public var inPoint: Time?
    public var outPoint: Time?
    /// In and out marks in media files, for the source viewer, one entry per marked file (Marks.swift).
    public var sourceMarks: [SourceMarks]
    /// Timelines of their own, placed on a timeline as compound clips (Nesting.swift). Older files have none.
    public var nested: [NestedSequence] = []
    /// Set (and never saved) on a project made by `focused(on:)`: `tracks` are then this nested sequence's tracks,
    /// being edited, and the main timeline waits in the project it came from.
    public internal(set) var focusedSequence: UUID? = nil
    /// The mix's master fader, after every track (Mixer.swift).
    public var masterVolume: Double = 1
    /// The Project panel's bins, labels, ratings, notes, subclips and smart bins; read and change it as `panel`
    /// (Bins.swift). nil, and not saved, while there is none: older files open with all media at the top.
    var panelStore: ProjectPanel? = nil
    /// Track, submix and master effects, submixes, outputs and sends; read and change it as `mix`
    /// (MixRouting.swift). nil, and not saved, while nothing is set.
    var mixStore: MixRouting? = nil

    private enum CodingKeys: String, CodingKey {
        case format, id, name, settings, media, tracks, markers
        case inPoint, outPoint, sourceMarks
        case nested
        case masterVolume
        case panelStore = "panel"
        case mixStore = "mix"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decode(Int.self, forKey: .format)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        settings = try c.decode(ProjectSettings.self, forKey: .settings)
        media = try c.decode([MediaItem].self, forKey: .media)
        tracks = try c.decode([Track].self, forKey: .tracks)
        markers = try c.decodeIfPresent([Marker].self, forKey: .markers) ?? []
        inPoint = try c.decodeIfPresent(Time.self, forKey: .inPoint)
        outPoint = try c.decodeIfPresent(Time.self, forKey: .outPoint)
        sourceMarks = try c.decodeIfPresent([SourceMarks].self, forKey: .sourceMarks) ?? []
        nested = try c.decodeIfPresent([NestedSequence].self, forKey: .nested) ?? []
        masterVolume = try c.decodeIfPresent(Double.self, forKey: .masterVolume) ?? 1
        panelStore = try c.decodeIfPresent(ProjectPanel.self, forKey: .panelStore)
        mixStore = try c.decodeIfPresent(MixRouting.self, forKey: .mixStore)
    }

    public init(id: UUID = UUID(), name: String, settings: ProjectSettings = ProjectSettings()) {
        format = Project.currentFormat
        self.id = id; self.name = name; self.settings = settings
        media = []
        markers = []
        sourceMarks = []
        tracks = [Track(kind: .video, name: "V1"), Track(kind: .audio, name: "A1")]
    }

    public var duration: Time { tracks.map(\.end).max() ?? .zero }
    public var videoTracks: [Track] { tracks.filter { $0.kind == .video } }
    public var audioTracks: [Track] { tracks.filter { $0.kind == .audio } }
    public var isEmpty: Bool { tracks.allSatisfy { $0.clips.isEmpty } }

    public func mediaItem(_ id: UUID) -> MediaItem? { media.first { $0.id == id } }
    public func track(_ id: UUID) -> Track? { tracks.first { $0.id == id } }

    public func locate(_ clipID: UUID) -> (track: Int, clip: Int)? {
        for (t, track) in tracks.enumerated() {
            if let c = track.clips.firstIndex(where: { $0.id == clipID }) { return (t, c) }
        }
        return nil
    }
    public func clip(_ clipID: UUID) -> Clip? { locate(clipID).map { tracks[$0.track].clips[$0.clip] } }
}

public enum ProjectFile {
    public enum Failure: Error, Equatable { case newerFormat(Int) }

    public static func encode(_ project: Project) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(project)
    }

    public static func decode(_ data: Data) throws -> Project {
        struct Head: Decodable { var format: Int }
        let format = try JSONDecoder().decode(Head.self, from: data).format
        // A project saved by a newer app may hold things this one would drop on the next save: don't open it.
        guard format <= Project.currentFormat else { throw Failure.newerFormat(format) }
        return try JSONDecoder().decode(Project.self, from: data)
    }
}
