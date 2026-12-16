import Foundation

// A project as one file to share (AirDrop, Files, another device, the Windows app): a `.destinova` file, which is an
// ordinary zip (Zip.swift) holding the project folder's lasting parts:
//
//   manifest.json        what is inside (`ArchiveManifest`), always the first entry
//   project.json         the project, as `ProjectFile` writes it
//   thumbnail.jpg        its picture, when it has one
//   Media/…              the media files (all of them, only the used parts, or none: `ArchiveMediaMode`)
//   LUTs/…  Transcripts/…  Analysis/…
//
// Caches (Waveforms, Cache, proxies), the list's summary.json, the undo-cleanup list and the saved versions stay
// behind: they are made again, or belong to the device.

public enum ProjectArchive {
    public static let fileExtension = "destinova"
    /// The exported type (App/project.yml declares it).
    public static let typeIdentifier = "com.destinova.studio.project"
    public static let mimeType = "application/vnd.destinova.project+zip"

    public static let manifestPath = "manifest.json"
    public static let projectPath = "project.json"
    public static let thumbnailPath = "thumbnail.jpg"
    public static let mediaFolder = "Media"
    /// The folders of a project folder that travel with it, besides Media.
    public static let sideFolders = ["LUTs", "Transcripts", "Analysis"]

    /// Whether a file of a project folder (its path inside the folder, "/" between folders) goes in an archive.
    /// Media files are chosen by the project (only those its media items name), not by this.
    public static func includes(_ relativePath: String) -> Bool {
        guard let parts = try? ZipPath.components(relativePath), let first = parts.first else { return false }
        if parts.count == 1 { return first == thumbnailPath }
        // Hidden files (".DS_Store", a half-written "…tmp") never.
        guard !parts.contains(where: { $0.hasPrefix(".") }) else { return false }
        return sideFolders.contains(first)
    }

    /// "Trip.destinova" for a project named "Trip": the name without what a file name can't hold on any system.
    public static func fileName(for projectName: String) -> String {
        let unwanted = Set("/\\:*?\"<>|".unicodeScalars)
        var cleaned = String.UnicodeScalarView()
        for scalar in projectName.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: cleaned.append(" ")
            default: cleaned.append(unwanted.contains(scalar) ? " " : scalar)
            }
        }
        var stem = String(String(cleaned).split(separator: " ").joined(separator: " ").prefix(60))
        while stem.utf8.count > 180 { stem.removeLast() }
        stem = stem.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return (stem.isEmpty ? "Project" : stem) + "." + fileExtension
    }

    /// The media file's path in the archive.
    public static func mediaPath(_ fileName: String) -> String { mediaFolder + "/" + fileName }

    // MARK: Importing

    /// The archive's project made ready to be a new project on this device: a new id (so the same archive can be
    /// opened twice, and never replaces the project it came from), and every media item whose file isn't in the
    /// archive unlinked (`fileName` empty), so the usual relinking finds it (`Project.unlinkedMedia`).
    /// `present` holds the file names found in its Media folder. Gives the items that were unlinked.
    public static func prepareImport(_ project: Project, newID: UUID, present: Set<String>)
        -> (project: Project, unlinked: [MediaItem]) {
        var p = project
        p.id = newID
        var unlinked: [MediaItem] = []
        for i in p.media.indices where p.media[i].hasFile && !p.media[i].fileName.isEmpty {
            if !present.contains(p.media[i].fileName) || !ZipPath.isSafe(mediaPath(p.media[i].fileName)) {
                unlinked.append(p.media[i])
                p.media[i].fileName = ""
            }
        }
        return (p, unlinked)
    }
}

/// How much of the media goes in an archive.
public enum ArchiveMediaMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Every media file, whole.
    case all
    /// Only the parts of video and sound files the timelines use, plus handles; pictures whole; unused media left
    /// out. Smaller, but trimming can't be undone on the other side.
    case trimmed
    /// No media: the project file and its side files only. The other side relinks its own copies.
    case none

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: return "All media"
        case .trimmed: return "Used parts only"
        case .none: return "Project only (no media)"
        }
    }
}

/// One media item's file as the archive holds it.
public struct ArchivedMedia: Hashable, Codable, Sendable {
    public var mediaID: UUID
    /// Its name in the archive's Media folder (the media item's `fileName` in the archive's project); empty when
    /// the file isn't in the archive.
    public var fileName: String
    /// The file's name in the project it came from.
    public var originalFileName: String
    /// Where the archived file starts in the original file: zero unless trimmed.
    public var sourceOffset: Time
    /// How long the archived file plays (zero for a picture).
    public var duration: Time
    public var byteCount: Int64

    public init(mediaID: UUID, fileName: String, originalFileName: String, sourceOffset: Time = .zero,
                duration: Time, byteCount: Int64) {
        self.mediaID = mediaID; self.fileName = fileName; self.originalFileName = originalFileName
        self.sourceOffset = sourceOffset; self.duration = duration; self.byteCount = byteCount
    }

    public var isIncluded: Bool { !fileName.isEmpty }
}

/// `manifest.json`: what an archive holds, readable without the project file (a list can show it, the Windows app
/// can check it). Dates are ISO 8601, times whole flicks, like everywhere else.
public struct ArchiveManifest: Hashable, Codable, Sendable {
    public static let currentFormat = 1
    public static let kindValue = "destinova.project-archive"

    public var format: Int
    /// Always `kindValue`: tells this file from any other zip.
    public var kind: String
    public var created: Date
    /// "Destinova Studio 0.1.0 (iOS)": what wrote it.
    public var creator: String
    public var projectID: UUID
    public var projectName: String
    /// The project file's `format`.
    public var projectFormat: Int
    public var duration: Time
    public var mediaMode: ArchiveMediaMode
    /// The extra media kept around each used part, when trimmed.
    public var handle: Time
    public var media: [ArchivedMedia]

    public init(created: Date = Date(), creator: String, project: Project, mediaMode: ArchiveMediaMode,
                handle: Time = .zero, media: [ArchivedMedia]) {
        format = ArchiveManifest.currentFormat
        kind = ArchiveManifest.kindValue
        self.created = created
        self.creator = creator
        projectID = project.id
        projectName = project.name
        projectFormat = project.format
        duration = project.duration
        self.mediaMode = mediaMode
        self.handle = handle
        self.media = media
    }

    private enum CodingKeys: String, CodingKey {
        case format, kind, created, creator, projectID, projectName, projectFormat, duration, mediaMode, handle, media
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decode(Int.self, forKey: .format)
        kind = try c.decode(String.self, forKey: .kind)
        created = try c.decodeIfPresent(Date.self, forKey: .created) ?? Date(timeIntervalSince1970: 0)
        creator = try c.decodeIfPresent(String.self, forKey: .creator) ?? ""
        projectID = try c.decode(UUID.self, forKey: .projectID)
        projectName = try c.decodeIfPresent(String.self, forKey: .projectName) ?? ""
        projectFormat = try c.decodeIfPresent(Int.self, forKey: .projectFormat) ?? 1
        duration = try c.decodeIfPresent(Time.self, forKey: .duration) ?? .zero
        mediaMode = try c.decodeIfPresent(ArchiveMediaMode.self, forKey: .mediaMode) ?? .all
        handle = try c.decodeIfPresent(Time.self, forKey: .handle) ?? .zero
        media = try c.decodeIfPresent([ArchivedMedia].self, forKey: .media) ?? []
    }

    public var totalMediaBytes: Int64 { media.reduce(0) { $0 + $1.byteCount } }

    public enum Failure: Error, Equatable {
        /// Not a project archive (another zip, or no manifest).
        case notAnArchive
        /// Made by a newer app: its project may hold things this one would lose.
        case newerFormat(Int)
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> ArchiveManifest {
        struct Head: Decodable { var format: Int?; var kind: String? }
        guard let head = try? JSONDecoder().decode(Head.self, from: data), head.kind == kindValue,
              let format = head.format else { throw Failure.notAnArchive }
        guard format <= currentFormat else { throw Failure.newerFormat(format) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ArchiveManifest.self, from: data)
    }
}

// MARK: - Trimming media to the parts used

/// The part of a media file kept in a trimmed archive, and the file name it gets there.
public struct MediaTrim: Hashable, Sendable {
    public var range: TimeRange
    public var fileName: String

    public init(range: TimeRange, fileName: String) { self.range = range; self.fileName = fileName }
}

extension Project {
    /// Every clip on every timeline: the main one and each nested sequence (multicam angles included).
    public var everyClip: [Clip] {
        tracks.flatMap(\.clips) + nested.flatMap { $0.tracks.flatMap(\.clips) }
    }

    /// The ids of media items some clip uses, on any timeline (the main one and every nested sequence, multicam
    /// angles included). `unusedMedia` (Remove unused media) and `trimmingMedia` (archives) both go by it.
    public var mediaUsedAnywhere: Set<UUID> { Set(everyClip.map(\.mediaID)) }

    /// For each video and sound file the timelines use, the one stretch of it that covers every use, widened by
    /// `handle` on both sides (so a trim can still be moved a little) and kept inside the file; when that is the
    /// whole file, it isn't listed (there is nothing to cut). Pictures, titles and sequences aren't listed.
    public func usedMediaRanges(handle: Time) -> [UUID: TimeRange] {
        var spans: [UUID: (start: Time, end: Time)] = [:]
        for clip in everyClip {
            guard let item = mediaItem(clip.mediaID), item.kind == .video || item.kind == .audio,
                  item.hasFile, item.duration > .zero else { continue }
            let range = clip.sourceRange
            // A freeze frame uses one frame at `sourceStart`.
            let frame = (item.frameRate ?? settings.frameRate).frame
            let end = max(range.end, range.start + frame)
            if let old = spans[clip.mediaID] {
                spans[clip.mediaID] = (min(old.start, range.start), max(old.end, end))
            } else {
                spans[clip.mediaID] = (range.start, end)
            }
        }
        var out: [UUID: TimeRange] = [:]
        for (id, span) in spans {
            guard let item = mediaItem(id) else { continue }
            let start = max(.zero, span.start - max(.zero, handle))
            let end = min(item.duration, span.end + max(.zero, handle))
            guard end > start, start > .zero || end < item.duration else { continue }
            out[id] = TimeRange(start: start, end: end)
        }
        return out
    }

    /// The project as it reads once each file in `trims` is cut down to its range and renamed: media lengths,
    /// clips' `sourceStart`, stabilisation ranges and source marks all move back by the range's start, so every
    /// clip shows the same frames. Media no clip uses, on any timeline, goes (with its source marks).
    public func trimmingMedia(_ trims: [UUID: MediaTrim]) -> Project {
        var p = self
        let used = mediaUsedAnywhere
        p.media.removeAll { $0.hasFile && !used.contains($0.id) }
        let kept = Set(p.media.map(\.id))
        p.sourceMarks.removeAll { !kept.contains($0.mediaID) }
        for i in p.media.indices {
            guard let trim = trims[p.media[i].id] else { continue }
            p.media[i].fileName = trim.fileName
            if var grid = p.media[i].beats?.cleaned(length: p.media[i].duration) {
                // Keep a beat at the file end as a boundary for remix. The first retained
                // beat keeps its place in the bar, even when the handle starts mid-beat.
                let beats = grid.beats.drop(while: { $0 < trim.range.start }).prefix(while: { $0 <= trim.range.end })
                let bar = grid.beatsPerBar
                grid.firstDownbeat = (grid.firstDownbeat + bar - beats.startIndex % bar) % bar
                grid.beats = beats.map { $0 - trim.range.start }
                p.media[i].beats = grid.beats.isEmpty ? nil : grid
            }
            p.media[i].duration = trim.range.duration
            if let streams = p.media[i].audioStreams {
                p.media[i].audioStreams = streams.map { stream in
                    var cut = stream
                    cut.duration = min(max(.zero, stream.duration - trim.range.start), trim.range.duration)
                    return cut
                }
            }
        }
        func shift(_ clip: inout Clip) {
            guard let trim = trims[clip.mediaID] else { return }
            let offset = trim.range.start
            clip.sourceStart = clip.sourceStart - offset
            // Keep keys outside the retained interval too. They may control
            // interpolation at either edge of the first or last visible clip.
            clip.shiftSourceKeyframes(by: .zero - offset)
            if let edits = clip.censors {
                // Match the trimmed transcript's source ranges so a reviewed
                // word still covers the same sound and can be edited again.
                let kept = edits.compactMap { edit -> WordCensor? in
                    let start = max(edit.source.start, offset)
                    let end = min(edit.source.end, trim.range.end)
                    guard start < end else { return nil }
                    // Reverse samples can include speech outside the retained file.
                    // Their original clip bounds and direction are unknown after edits,
                    // so a partial word cannot be safely sliced. Keep it muted instead.
                    let mute = edit.sound == .reverse && (start != edit.source.start || end != edit.source.end)
                    return WordCensor(source: TimeRange(start: start - offset, end: end - offset),
                                      stream: edit.stream, sound: mute ? .mute : edit.sound, pitch: edit.pitch,
                                      level: edit.level, replacement: mute ? nil : edit.replacement)
                }
                clip.censors = kept.isEmpty ? nil : kept
            }
            if var s = clip.stabilization {
                s.sourceRange.start = s.sourceRange.start - offset
                clip.stabilization = s
            }
        }
        for t in p.tracks.indices { for c in p.tracks[t].clips.indices { shift(&p.tracks[t].clips[c]) } }
        for n in p.nested.indices {
            for t in p.nested[n].tracks.indices {
                for c in p.nested[n].tracks[t].clips.indices { shift(&p.nested[n].tracks[t].clips[c]) }
            }
        }
        for m in p.sourceMarks.indices {
            guard let trim = trims[p.sourceMarks[m].mediaID] else { continue }
            func moved(_ t: Time?) -> Time? {
                guard let t else { return nil }
                return min(max(.zero, t - trim.range.start), trim.range.duration)
            }
            p.sourceMarks[m].inPoint = moved(p.sourceMarks[m].inPoint)
            p.sourceMarks[m].outPoint = moved(p.sourceMarks[m].outPoint)
        }
        // Subclips move with their media and keep only what is left of it; one with nothing left goes.
        if p.panelStore != nil {
            var panel = p.panel
            panel.subclips = panel.subclips.compactMap { sub in
                guard let trim = trims[sub.mediaID] else { return sub }
                let start = max(sub.range.start, trim.range.start), end = min(sub.range.end, trim.range.end)
                guard end > start else { return nil }
                var s = sub
                s.range = TimeRange(start: start - trim.range.start, end: end - trim.range.start)
                return s
            }
            p.panel = panel
            p.prunePanel()
        }
        return p
    }
}

extension Transcript {
    /// The words heard in `range` of the file, timed from the range's start (for a trimmed copy of the file).
    public func trimmed(to range: TimeRange) -> Transcript {
        let kept = words.compactMap { w -> TranscriptWord? in
            guard w.end > range.start, w.start < range.end else { return nil }
            let start = max(w.start, range.start), end = min(w.end, range.end)
            var clipped = w
            clipped.start = start - range.start
            clipped.duration = end - start
            return clipped
        }
        var out = Transcript(mediaID: mediaID, locale: locale, words: kept, speakers: speakers)
        out.format = format
        return out
    }
}

extension MotionAnalysis {
    /// The frames read in `range` of the file, timed from the range's start (for a trimmed copy of the file); nil
    /// when none are left. The first frame kept becomes the one the steps start from.
    public func trimmed(to range: TimeRange) -> MotionAnalysis? {
        var times: [Time] = [], steps: [CameraPose] = []
        for (t, s) in zip(self.times, self.steps) where t >= range.start && t <= range.end {
            times.append(t - range.start)
            steps.append(times.count == 1 ? CameraPose() : s)
        }
        guard !times.isEmpty else { return nil }
        let start = max(sourceRange.start, range.start), end = min(sourceRange.end, range.end)
        return MotionAnalysis(id: id, mediaID: mediaID,
                              sourceRange: TimeRange(start: start - range.start, duration: max(.zero, end - start)),
                              aspect: aspect, times: times, steps: steps)
    }
}
