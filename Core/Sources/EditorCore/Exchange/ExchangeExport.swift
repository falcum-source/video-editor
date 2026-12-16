import Foundation

/// The interchange files a project can be written as, for opening it in another editor on a computer: the reverse
/// of `ImportFormat`. Only the edit travels (clips, their places and timing, links, transitions, simple settings);
/// what the other editor has no equivalent for is listed in `ExchangeExport.warnings`.
public enum ExchangeFormat: String, Sendable, CaseIterable, Identifiable, Codable {
    /// FCPXML 1.10: Final Cut Pro 10.6 and later, DaVinci Resolve, LumaFusion.
    case fcpxml
    /// Final Cut Pro 7 XML (`xmeml` version 4): Premiere Pro, DaVinci Resolve, Avid (through a converter).
    case xmeml
    /// CMX 3600 EDL: any editor; only the first video track and up to four audio tracks, cuts and dissolves.
    case edl

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .fcpxml: return "Final Cut Pro / DaVinci Resolve (FCPXML)"
        case .xmeml: return "Premiere Pro (XML)"
        case .edl: return "EDL (CMX 3600)"
        }
    }

    /// The action that opens the export with this format chosen (ActionList.swift).
    public var actionID: String {
        switch self {
        case .fcpxml: return "file.exportFCPXML"
        case .xmeml: return "file.exportPremiereXML"
        case .edl: return "file.exportEDL"
        }
    }

    public init?(actionID: String) {
        guard let format = ExchangeFormat.allCases.first(where: { $0.actionID == actionID }) else { return nil }
        self = format
    }

    public var fileExtension: String {
        switch self {
        case .fcpxml: return "fcpxml"
        case .xmeml: return "xml"
        case .edl: return "edl"
        }
    }
}

public struct ExchangeOptions: Hashable, Sendable {
    /// The folder beside the file that holds the media; paths in the file are relative to it ("Media/Beach.mov").
    public var mediaFolder: String
    /// When set, media paths are absolute `file://` URLs in this folder instead (where the files will be on the
    /// computer that opens the file). Final Cut Pro wants absolute paths; without them it asks to relink.
    public var mediaBaseURL: URL?
    /// The timecode hour the timeline starts at in an EDL and Final Cut Pro 7 XML (1: 01:00:00:00, the usual).
    public var startHour: Int

    public init(mediaFolder: String = "Media", mediaBaseURL: URL? = nil, startHour: Int = 1) {
        self.mediaFolder = mediaFolder
        self.mediaBaseURL = mediaBaseURL
        self.startHour = max(0, min(23, startHour))
    }
}

/// A media file the exported file refers to.
public struct ExchangeMediaFile: Hashable, Sendable {
    public var mediaID: UUID
    /// The file's name in the project's media folder ("" for media that isn't linked).
    public var projectFileName: String
    /// Its name in the exported media folder: the media's own name, made unique.
    public var exportedName: String

    public init(mediaID: UUID, projectFileName: String, exportedName: String) {
        self.mediaID = mediaID; self.projectFileName = projectFileName; self.exportedName = exportedName
    }
}

/// A written interchange file.
public struct ExchangeExport: Sendable {
    public var format: ExchangeFormat
    /// "Holiday.fcpxml": the project's name made safe for a file name.
    public var fileName: String
    public var data: Data
    /// Every file with media the file refers to, in the order first used.
    public var media: [ExchangeMediaFile]
    /// What couldn't be written, or was changed to fit, in plain words for the user.
    public var warnings: [String]

    public init(format: ExchangeFormat, fileName: String, data: Data, media: [ExchangeMediaFile], warnings: [String]) {
        self.format = format; self.fileName = fileName; self.data = data; self.media = media; self.warnings = warnings
    }

    public var text: String { String(decoding: data, as: UTF8.self) }
}

public enum ExchangeExporter {
    /// Writes the project's main timeline (`rootProject`'s tracks; nested sequences go in as compound clips).
    public static func export(_ project: Project, format: ExchangeFormat,
                              options: ExchangeOptions = ExchangeOptions()) -> ExchangeExport {
        var context = ExchangeContext(project: project, options: options)
        let text: String
        switch format {
        case .fcpxml: text = FCPXMLExporter.write(&context)
        case .xmeml: text = XMEMLExporter.write(&context)
        case .edl: text = EDLExporter.write(&context)
        }
        let used = context.usedMedia.compactMap { id -> ExchangeMediaFile? in
            guard let item = project.mediaItem(id), let name = context.names[id] else { return nil }
            return ExchangeMediaFile(mediaID: id, projectFileName: item.fileName, exportedName: name)
        }
        if context.unlinked > 0 {
            context.warnings.note(context.unlinked == 1 ? "1 media file isn't linked; the file names it, but it can't be included"
                                  : "\(context.unlinked) media files aren't linked; the file names them, but they can't be included", nil)
        }
        return ExchangeExport(format: format, fileName: ExchangeContext.safeFileName(project.name) + "." + format.fileExtension,
                              data: Data(text.utf8), media: used, warnings: context.warnings.list)
    }
}

/// Things the other editor can't have, gathered by kind with the clips they are on.
struct ExchangeWarnings {
    private var order: [String] = []
    private var clips: [String: [String]] = [:]

    mutating func note(_ what: String, _ clip: String?) {
        if clips[what] == nil { order.append(what); clips[what] = [] }
        if let clip, !clips[what]!.contains(clip) { clips[what]!.append(clip) }
    }

    var list: [String] {
        order.map { what in
            let names = clips[what] ?? []
            guard !names.isEmpty else { return what + "." }
            let shown = names.prefix(3).map { "\u{201C}\($0)\u{201D}" }
            var text = shown.joined(separator: ", ")
            if names.count > 3 { text += " and \(names.count - 3) more" }
            return "\(what) (\(text))."
        }
    }
}

/// What every exporter shares: the project, readable names for its media files, the warnings, and the timelines
/// made ready to write (`timeline(_:)`).
struct ExchangeContext {
    let project: Project
    let options: ExchangeOptions
    /// The exported file name for every media item with a file.
    let names: [UUID: String]
    var warnings = ExchangeWarnings()
    private(set) var usedMedia: [UUID] = []
    private var usedSet = Set<UUID>()
    var unlinked = 0

    init(project: Project, options: ExchangeOptions) {
        self.project = project
        self.options = options
        var names: [UUID: String] = [:]
        var taken = Set<String>()
        for item in project.media where item.hasFile {
            let ext = (item.fileName as NSString).pathExtension
            var base = ExchangeContext.safeFileName(item.name)
            if !ext.isEmpty, (base as NSString).pathExtension.lowercased() == ext.lowercased() {
                base = (base as NSString).deletingPathExtension
            }
            if base.isEmpty { base = "Media" }
            var name = ext.isEmpty ? base : base + "." + ext
            var n = 2
            while taken.contains(name.lowercased()) {
                name = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
                n += 1
            }
            taken.insert(name.lowercased())
            names[item.id] = name
        }
        self.names = names
    }

    /// A name a file can have on any computer: no slashes, colons or control characters, not starting with a dot.
    static func safeFileName(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        var out = String(String.UnicodeScalarView(name.unicodeScalars.map { bad.contains($0) ? "-" : $0 }))
        out = out.trimmingCharacters(in: .whitespacesAndNewlines)
        while out.hasPrefix(".") { out.removeFirst() }
        if out.count > 120 { out = String(out.prefix(120)) }
        return out.isEmpty ? "Project" : out
    }

    mutating func use(_ item: MediaItem) {
        guard item.hasFile, usedSet.insert(item.id).inserted else { return }
        usedMedia.append(item.id)
        if item.fileName.isEmpty { unlinked += 1 }
    }

    /// Where a media file is, as the exported file should say it: relative to the file ("Media/Beach.mov") or, with
    /// `mediaBaseURL`, an absolute file URL.
    func mediaURL(_ item: MediaItem, absoluteStyle: Bool = false) -> String {
        let name = names[item.id] ?? item.name
        if let base = options.mediaBaseURL {
            return base.appendingPathComponent(name, isDirectory: false).absoluteString
        }
        let relative = options.mediaFolder.isEmpty ? name : options.mediaFolder + "/" + name
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: ";?#"))
        return relative.addingPercentEncoding(withAllowedCharacters: allowed) ?? relative
    }

    /// A clip's name for warnings and the file: its media's name, or a title's first words.
    func label(_ clip: Clip) -> String {
        if let title = clip.title {
            let first = title.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            return first.isEmpty ? "Title" : String(first.prefix(40))
        }
        return project.mediaItem(clip.mediaID)?.name ?? "Clip"
    }

    // MARK: Timelines made ready to write

    /// A timeline as the exporters write it: a video clip that plays its own sound gets that sound as a linked clip
    /// of its own on an extra audio track (every editor these files are for keeps picture and sound apart), and
    /// it is silenced.
    func timeline(_ tracks: [Track]) -> [Track] {
        var out = tracks
        var extra: [Int: Track] = [:]   // by video track index
        for t in out.indices where out[t].kind == .video {
            for c in out[t].clips.indices {
                let clip = out[t].clips[c]
                guard !clip.muted, playsOwnSound(clip, in: tracks) else { continue }
                var sound = clip
                sound.id = UUID()
                let link = clip.linkID ?? UUID()
                sound.linkID = link
                sound.opacity = 1; sound.transform = .identity; sound.effects = []; sound.masks = []
                sound.keyframes = ClipKeyframes(volume: clip.keyframes.volume)
                sound.title = nil; sound.graphic = nil
                out[t].clips[c].linkID = link
                out[t].clips[c].muted = true
                out[t].clips[c].audioEffects = []
                // Audio detached for interchange still runs through the
                // original channel fader, even inside a nested sequence.
                if extra[t] == nil {
                    var channel = Track(kind: .audio, name: out[t].name + " sound", muted: out[t].muted)
                    channel.volume = out[t].volume
                    channel.pan = out[t].pan
                    channel.solo = out[t].solo
                    extra[t] = channel
                }
                extra[t]?.clips.append(sound)
            }
        }
        for t in extra.keys.sorted() { out.append(extra[t]!) }
        return out
    }

    /// The same as `Project.playsOwnSound`, for any timeline (a nested sequence's too).
    func playsOwnSound(_ clip: Clip, in tracks: [Track]) -> Bool {
        guard project.hasSound(clip) else { return false }
        guard let link = clip.linkID else { return true }
        return !tracks.contains { $0.kind == .audio && $0.clips.contains { $0.linkID == link && $0.mediaID == clip.mediaID } }
    }

    /// The transitions that play on a track, by the id of the clip they lead into.
    func transitions(_ tracks: [Track], track t: Int) -> [UUID: PlayedTransition] {
        var view = project
        view.tracks = tracks
        var out: [UUID: PlayedTransition] = [:]
        for played in view.playedTransitions(trackIndex: t) { out[played.incoming.id] = played }
        return out
    }

    /// The tracks a compound clip shows: its sequence's, or for a multicam clip only its angle's picture and the
    /// sound it plays.
    func sequenceTracks(of clip: Clip) -> [Track]? {
        guard let seq = project.nestedSequence(clip.mediaID) else { return nil }
        guard let multicam = seq.multicam, let a = clip.multicamAngle, multicam.angles.indices.contains(a) else {
            return seq.tracks
        }
        let angle = multicam.angles[a]
        let soundAngle = multicam.audioFollowsVideo || !multicam.angles.indices.contains(multicam.audioAngle)
            ? angle : multicam.angles[multicam.audioAngle]
        let keep = Set([angle.videoTrackID, soundAngle.audioTrackID].compactMap { $0 })
        return seq.tracks.filter { keep.contains($0.id) }
    }

    /// Notes what a clip has that these files can't hold. `speedRamp`: whether a speed ramp can be written
    /// (FCPXML) or becomes the average speed.
    mutating func noteUnsupported(_ clip: Clip, kind: TrackKind, rampsWritten: Bool, keyframesWritten: Set<ClipProperty>,
                                  easedKeyframesWritten: Bool) {
        let name = label(clip)
        let item = project.mediaItem(clip.mediaID)
        if kind == .video {
            if !clip.effects.isEmpty { warnings.note("Effects aren't in the file", name) }
            if !clip.color.isIdentity { warnings.note("Colour adjustments aren't in the file", name) }
            if !clip.masks.isEmpty { warnings.note("Masks aren't in the file", name) }
            if clip.blendMode != .normal { warnings.note("Blend modes aren't in the file", name) }
            if clip.stabilization != nil { warnings.note("Stabilisation isn't in the file", name) }
            if clip.graphic != nil { warnings.note("Graphics' shapes aren't in the file; their words are", name) }
            if clip.transform.fit == .stretch { warnings.note("Stretched clips are fitted instead", name) }
            if item?.kind == .sequence, clip.multicamAngle != nil {
                warnings.note("Multicam clips are written as compound clips of the angle in use", name)
            }
        }
        if !clip.audioEffects.isEmpty, kind == .audio { warnings.note("Sound effects aren't in the file", name) }
        if clip.speedRamp != nil, !rampsWritten { warnings.note("Speed ramps are written as the clip's average speed", name) }
        if clip.freeze, !rampsWritten { warnings.note("Freeze frames are written as a still of normal speed", name) }
        for property in ClipProperty.allCases where !clip.keyframes[property].isEmpty && (property == .volume) == (kind == .audio) {
            if !keyframesWritten.contains(property) {
                warnings.note("Changes over time to \(property.exchangeName) aren't in the file", name)
            } else if !easedKeyframesWritten, clip.keyframes[property].dropLast().contains(where: { $0.easing != .linear }) {
                warnings.note("Keyframe curves are written as straight lines", name)
            }
        }
        if let title = clip.title {
            if title.animation != .none { warnings.note("Title animations aren't in the file", name) }
            if title.background.alpha > 0 { warnings.note("Boxes behind titles aren't in the file", name) }
            if title.highlight != nil || title.highlightBackground != nil || title.emphasisColor != nil {
                warnings.note("Word highlights aren't in the file", name)
            }
        }
    }

    /// Where a keyframe (at a source time) is on the timeline; nil when the clip's timing isn't a straight line
    /// (ramp, reverse, freeze), where keyframes can't be placed exactly.
    func timelineTime(of keyframe: Keyframe, in clip: Clip) -> Time? {
        guard clip.speedRamp == nil, !clip.reversed, !clip.freeze, clip.speed > 0 else { return nil }
        return clip.start + (keyframe.time - clip.sourceStart).scaled(by: 1 / clip.speed)
    }

    /// The clip's average speed (ramps included); negative when reversed. 0 for a freeze frame.
    func averageSpeed(_ clip: Clip) -> Double {
        if clip.freeze { return 0 }
        let source = clip.sourceDuration
        guard clip.duration > .zero else { return 1 }
        let speed = Double(source.flicks) / Double(clip.duration.flicks)
        return clip.reversed ? -speed : speed
    }
}

extension ClipProperty {
    var exchangeName: String {
        switch self {
        case .opacity: return "opacity"
        case .volume: return "volume"
        case .scale: return "size"
        case .x, .y: return "position"
        case .rotation: return "rotation"
        }
    }
}

extension MediaItem {
    /// Exchange files describe channels in file order, not AVFoundation track
    /// IDs. Old projects without channel metadata keep their stereo default.
    var exchangeChannelCounts: [Int] {
        guard let streams = audioStreams, !streams.isEmpty else { return [2] }
        return streams.sorted { $0.index < $1.index }.map {
            (1...64).contains($0.channels) ? $0.channels : (streams.count == 1 ? 2 : 1)
        }
    }
}
