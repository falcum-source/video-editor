import Foundation

public enum MediaKind: String, Codable, Sendable { case video, audio, image }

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

    public init(id: UUID = UUID(), name: String, kind: MediaKind, fileName: String, duration: Time,
                width: Int = 0, height: Int = 0, frameRate: FrameRate? = nil, hasAudio: Bool = false) {
        self.id = id; self.name = name; self.kind = kind; self.fileName = fileName; self.duration = duration
        self.width = width; self.height = height; self.frameRate = frameRate; self.hasAudio = hasAudio
    }
}

/// Where a clip's picture sits in the frame. Position is in frame widths/heights from the centre; scale 1 fits the
/// picture inside the frame.
public struct ClipTransform: Hashable, Codable, Sendable {
    public var x: Double = 0
    public var y: Double = 0
    public var scale: Double = 1
    /// Degrees, clockwise.
    public var rotation: Double = 0

    public init(x: Double = 0, y: Double = 0, scale: Double = 1, rotation: Double = 0) {
        self.x = x; self.y = y; self.scale = scale; self.rotation = rotation
    }
    public static let identity = ClipTransform()
}

/// A piece of a media file placed on a track. A video clip carries its own sound (as in LumaFusion), so picture and
/// sound can't slip apart.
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

    public init(id: UUID = UUID(), mediaID: UUID, start: Time, duration: Time, sourceStart: Time = .zero,
                speed: Double = 1, volume: Double = 1, muted: Bool = false, opacity: Double = 1,
                transform: ClipTransform = .identity) {
        self.id = id; self.mediaID = mediaID; self.start = start; self.duration = duration
        self.sourceStart = sourceStart; self.speed = speed; self.volume = volume; self.muted = muted
        self.opacity = opacity; self.transform = transform
    }

    public var end: Time { start + duration }
    public var range: TimeRange { TimeRange(start: start, duration: duration) }
    /// How much of the media file it plays.
    public var sourceDuration: Time { duration.scaled(by: speed) }
    public var sourceRange: TimeRange { TimeRange(start: sourceStart, duration: sourceDuration) }

    /// The moment in the media file shown at a timeline time inside the clip.
    public func sourceTime(at time: Time) -> Time { sourceStart + (time - start).scaled(by: speed) }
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

    public init(id: UUID = UUID(), kind: TrackKind, name: String, clips: [Clip] = [], muted: Bool = false,
                hidden: Bool = false, locked: Bool = false) {
        self.id = id; self.kind = kind; self.name = name; self.clips = clips
        self.muted = muted; self.hidden = hidden; self.locked = locked
    }

    public var end: Time { clips.last?.end ?? .zero }
    public func clip(at time: Time) -> Clip? { clips.first { $0.range.contains(time) } }
}

public struct ProjectSettings: Hashable, Codable, Sendable {
    public var width: Int
    public var height: Int
    public var frameRate: FrameRate

    public init(width: Int = 1920, height: Int = 1080, frameRate: FrameRate = .fps30) {
        self.width = width; self.height = height; self.frameRate = frameRate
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

    public init(id: UUID = UUID(), name: String, settings: ProjectSettings = ProjectSettings()) {
        format = Project.currentFormat
        self.id = id; self.name = name; self.settings = settings
        media = []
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
