import Foundation

// Proxies: small copies of heavy video files that the preview plays instead of the originals. Export always reads
// the originals. The engine makes them (App: Engine/Proxies/); what is decided here is which files need one, how
// large it is and what it is called in the cache.

/// When proxies are made and used. A device setting, not part of the project.
public enum ProxyMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// None made by themselves, none used.
    case off
    /// Made for heavy files (`ProxyPolicy.isHeavy`) and used where ready.
    case auto
    /// Made for every video larger than a proxy, and for heavy ones, and used where ready.
    case always

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .off: return "Off"
        case .auto: return "Automatic"
        case .always: return "Always"
        }
    }

    /// Whether the preview plays proxies that are ready.
    public var usesProxies: Bool { self != .off }
}

/// Where a media item's proxy is.
public enum ProxyStatus: Hashable, Sendable {
    /// No proxy, and none being made.
    case none
    /// Waiting for the proxies before it.
    case queued
    /// Being made; `progress` 0…1.
    case making(progress: Double)
    /// Made; the preview plays it while proxies are on.
    case ready
    /// Making it failed; the preview plays the original.
    case failed

    public var isReady: Bool { self == .ready }
    /// Queued or being made.
    public var isBusy: Bool {
        switch self {
        case .queued, .making: return true
        default: return false
        }
    }
}

/// The video codec of a file, as far as proxies care.
public enum VideoCodecFamily: String, Codable, Sendable {
    case h264, hevc, prores, other
}

/// What the engine reads of a video file to decide whether it needs a proxy.
public struct VideoTraits: Hashable, Codable, Sendable {
    /// The encoded picture's size in pixels (either way up).
    public var width: Int
    public var height: Int
    /// The file's nominal frame rate (0: unknown).
    public var framesPerSecond: Double
    public var codec: VideoCodecFamily
    /// Bits per colour component (8 for most phone video, 10 for HDR or ProRes).
    public var bitsPerComponent: Int
    /// The video track's estimated data rate (0: unknown).
    public var bitsPerSecond: Double
    /// The picture's transfer function (HLG or PQ for HDR), nil when not read (taken as SDR). HDR files get an HDR
    /// proxy (10-bit HEVC, same transfer function and primaries), named apart (`ProxyCacheKey.fileName(hdr:)`).
    public var transfer: TransferFunction?

    public init(width: Int, height: Int, framesPerSecond: Double = 30, codec: VideoCodecFamily = .h264,
                bitsPerComponent: Int = 8, bitsPerSecond: Double = 0, transfer: TransferFunction? = nil) {
        self.width = width; self.height = height; self.framesPerSecond = framesPerSecond; self.codec = codec
        self.bitsPerComponent = bitsPerComponent; self.bitsPerSecond = bitsPerSecond; self.transfer = transfer
    }

    /// HLG or PQ.
    public var isHDR: Bool { (transfer ?? .sdr) != .sdr }

    /// The long and short sides.
    public var longSide: Int { max(width, height) }
    public var shortSide: Int { min(width, height) }
}

public enum ProxyPolicy {
    /// The long side of a proxy, in pixels: 1280 wide for landscape (1280 × 720 for 16:9).
    public static let longSide = 1280
    /// The smaller proxy size, for slower devices.
    public static let smallLongSide = 960
    /// HEVC above this data rate counts as heavy (iPhone 4K60 is about 50 Mbit/s; ProRes far above).
    public static let heavyHEVCBitsPerSecond: Double = 60_000_000
    /// Any codec above this data rate counts as heavy.
    public static let heavyBitsPerSecond: Double = 100_000_000
    /// The version of how proxies are made; raising it makes every proxy anew.
    public static let version = 1

    /// Larger than 1080p (more than 1920 × 1080 on either side).
    public static func isAbove1080p(_ t: VideoTraits) -> Bool { t.longSide > 1920 || t.shortSide > 1080 }

    /// Hard to decode smoothly while editing: larger than 1080p, 1080p above 60 fps, ProRes, 10-bit or more, or a
    /// high data rate.
    public static func isHeavy(_ t: VideoTraits) -> Bool {
        if isAbove1080p(t) { return true }
        if t.framesPerSecond > 60.5, t.longSide > 1280 { return true }
        if t.codec == .prores { return true }
        if t.bitsPerComponent > 8 { return true }
        if t.codec == .hevc, t.bitsPerSecond > heavyHEVCBitsPerSecond { return true }
        return t.bitsPerSecond > heavyBitsPerSecond
    }

    /// Whether a video with these traits gets a proxy by itself under `mode`.
    public static func wantsProxy(_ t: VideoTraits, mode: ProxyMode) -> Bool {
        guard t.width > 0, t.height > 0 else { return false }
        switch mode {
        case .off: return false
        case .auto: return isHeavy(t)
        case .always: return isHeavy(t) || t.longSide > longSide
        }
    }

    /// The proxy's encoded size for a file whose encoded picture is `width` × `height`: the long side at most
    /// `longSide`, the same shape, even sides (video is made of 2 × 2 colour blocks), never larger than the file.
    public static func proxySize(width: Int, height: Int, longSide: Int = ProxyPolicy.longSide) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (0, 0) }
        let long = max(width, height)
        let scale = min(1, Double(max(2, longSide)) / Double(long))
        func side(_ v: Int) -> Int { max(2, Int((Double(v) * scale / 2).rounded()) * 2) }
        return (min(side(width), width + width % 2), min(side(height), height + height % 2))
    }

    /// The data rate a proxy is made at: about 0.1 bits per pixel per frame, at least 2 and at most 12 Mbit/s.
    public static func proxyBitsPerSecond(width: Int, height: Int, framesPerSecond: Double) -> Int {
        let fps = framesPerSecond > 0 ? min(framesPerSecond, 240) : 30
        let raw = Double(width * height) * fps * 0.1
        return Int(min(12_000_000, max(2_000_000, raw)))
    }

    /// Frames between key frames in a proxy: about every half second, so scrubbing lands quickly.
    public static func keyFrameInterval(framesPerSecond: Double) -> Int {
        let fps = framesPerSecond > 0 ? framesPerSecond : 30
        return max(1, Int((fps / 2).rounded()))
    }
}

/// Names of the files in the proxy cache. One shared cache for every project: a duplicated project keeps its media
/// items' ids, so it finds the same proxies without copying them.
public enum ProxyCacheKey {
    /// The proxy's file name for a media item: its id, a short fingerprint of its file (name and size: an
    /// optimised or replaced file gets a new proxy) and how it was made. `byteCount` is the original file's size.
    /// `hdr`: an HDR proxy (10-bit HEVC keeping the file's HLG or PQ), named apart so the 8-bit Rec. 709 ones made
    /// of HDR files before are made anew; SDR files keep their names.
    public static func fileName(mediaID: UUID, fileName: String, byteCount: Int64,
                                longSide: Int = ProxyPolicy.longSide, hdr: Bool = false) -> String {
        let print = fingerprint(fileName + "|" + String(byteCount))
        return "\(mediaID.uuidString)-\(print)-v\(ProxyPolicy.version)\(hdr ? "-hdr" : "")-\(longSide).mov"
    }

    /// The name a proxy has while it is being made; one left behind was cut short (the app was closed).
    public static func partialName(_ finished: String) -> String {
        finished.hasSuffix(".mov") ? String(finished.dropLast(4)) + ".partial.mov" : finished + ".partial.mov"
    }

    /// Whether a cache file belongs to a media item (any fingerprint or version, finished or not).
    public static func belongs(_ cacheFileName: String, to mediaID: UUID) -> Bool {
        cacheFileName.hasPrefix(mediaID.uuidString + "-")
    }

    /// The media id a cache file is for, if it is a proxy's.
    public static func mediaID(of cacheFileName: String) -> UUID? {
        guard cacheFileName.count > 36 else { return nil }
        return UUID(uuidString: String(cacheFileName.prefix(36)))
    }

    public static func isPartial(_ cacheFileName: String) -> Bool { cacheFileName.hasSuffix(".partial.mov") }

    /// FNV-1a, 64 bits, as 16 hex digits: the same on every run and device (Swift's `hashValue` is not).
    public static func fingerprint(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let hex = String(hash, radix: 16)
        return String(repeating: "0", count: 16 - hex.count) + hex
    }
}

// MARK: Variable frame rate

/// What sampling a file's frame times found (`FrameTiming.analyze`).
public struct FrameTimingReport: Hashable, Sendable {
    /// How many frames were looked at.
    public var frames: Int
    /// The median time between frames.
    public var typicalFrame: Time
    /// The share of frame steps more than 25% away from the typical one (0…1).
    public var irregularShare: Double
    /// The constant rate the file would be made at (a common rate near its average).
    public var suggestedRate: FrameRate

    /// Frame times that wander enough to make the preview stutter: more than 5% of the steps off by over a quarter
    /// of a frame (a phone or screen recording that slowed down).
    public var isVariable: Bool { frames >= 10 && irregularShare > 0.05 }
}

public enum FrameTiming {
    /// Looks at a file's frame times (presentation times, any order; repeats are ignored).
    public static func analyze(_ times: [Time]) -> FrameTimingReport? {
        let sorted = Array(Set(times)).sorted()
        guard sorted.count >= 2 else { return nil }
        let steps = zip(sorted, sorted.dropFirst()).map { $1.flicks - $0.flicks }
        let ordered = steps.sorted()
        let median = ordered[ordered.count / 2]
        guard median > 0 else { return nil }
        let off = steps.filter { abs(Double($0 - median)) > Double(median) * 0.25 }.count
        let total = sorted.last!.flicks - sorted.first!.flicks
        let average = Double(total) / Double(steps.count)
        return FrameTimingReport(frames: sorted.count, typicalFrame: Time(flicks: median),
                                 irregularShare: Double(off) / Double(steps.count),
                                 suggestedRate: constantRate(forFrame: Time(flicks: median), average: average))
    }

    /// The common frame rate nearest the typical frame (falling back to the average when they disagree).
    static func constantRate(forFrame frame: Time, average: Double) -> FrameRate {
        let fps = Double(Time.perSecond) / Double(frame.flicks)
        let known: [FrameRate] = [.ntsc24, .fps24, .fps25, .ntsc30, .fps30, .fps50, .ntsc60, .fps60, FrameRate(120)]
        if let match = known.min(by: { abs($0.framesPerSecond - fps) < abs($1.framesPerSecond - fps) }),
           abs(match.framesPerSecond - fps) / fps < 0.03 {
            return match
        }
        let averageFPS = average > 0 ? Double(Time.perSecond) / average : 30
        return known.min(by: { abs($0.framesPerSecond - averageFPS) < abs($1.framesPerSecond - averageFPS) }) ?? .fps30
    }

    /// For each frame of a constant-rate copy `rate` lasting `duration` from `start`, the index in `sourceTimes`
    /// (sorted) of the source frame shown then: the last one that started at or before it. Frames are repeated or
    /// skipped so the picture stays where it was in time.
    public static func constantRateMap(sourceTimes: [Time], start: Time, duration: Time, rate: FrameRate) -> [Int] {
        guard !sourceTimes.isEmpty, duration > .zero else { return [] }
        let count = Int(max(1, (Double(duration.flicks) / Double(rate.frame.flicks)).rounded(.up)))
        var out: [Int] = []
        out.reserveCapacity(count)
        var i = 0
        for n in 0..<count {
            let t = start + rate.time(ofFrame: Int64(n))
            while i + 1 < sourceTimes.count, sourceTimes[i + 1] <= t { i += 1 }
            out.append(i)
        }
        return out
    }
}

// MARK: Media management

/// One place a media item is used.
public struct MediaUse: Hashable, Sendable {
    public var trackID: UUID
    public var clipID: UUID
    /// Where the clip is on the timeline.
    public var range: TimeRange
}

/// Disk space a project takes, in bytes.
public struct StorageUse: Hashable, Sendable {
    /// The media files themselves.
    public var media: Int64
    /// Proxies of its media.
    public var proxies: Int64
    /// Waveforms, thumbnails and other things that are made again when needed.
    public var caches: Int64
    /// The project file and the rest.
    public var other: Int64

    public init(media: Int64 = 0, proxies: Int64 = 0, caches: Int64 = 0, other: Int64 = 0) {
        self.media = media; self.proxies = proxies; self.caches = caches; self.other = other
    }

    public var total: Int64 { media + proxies + caches + other }
}

extension Project {
    /// Every media item with the clips of the timeline in `tracks` that use it, in timeline order (track by track).
    /// Items no clip uses have an empty list. For every timeline (nested sequences too): `mediaPlacements()` /
    /// `whereUsed(_:)` (BinSearch.swift).
    public var mediaUsage: [UUID: [MediaUse]] {
        var out = Dictionary(uniqueKeysWithValues: media.map { ($0.id, [MediaUse]()) })
        for track in tracks {
            for clip in track.clips {
                out[clip.mediaID, default: []].append(MediaUse(trackID: track.id, clipID: clip.id, range: clip.range))
            }
        }
        return out
    }

    /// The media items no clip uses, in the project's order.
    public var unusedMedia: [MediaItem] {
        // Every timeline counts, nested sequences and multicam included, so "Remove unused media" never takes
        // out what only a compound clip uses.
        // Call it on the whole project: a view of a nested sequence (`focused(on:)`) lacks the main timeline.
        let used = mediaUsedAnywhere
        return media.filter { !used.contains($0.id) && $0.id != focusedSequence }
    }

    /// Takes every media item no clip uses out of the project (with its source marks) and returns them. Their
    /// files are the engine's to remove.
    @discardableResult
    public mutating func removeUnusedMedia() -> [MediaItem] {
        let unused = unusedMedia
        guard !unused.isEmpty else { return [] }
        let gone = Set(unused.map(\.id))
        media.removeAll { gone.contains($0.id) }
        sourceMarks.removeAll { gone.contains($0.mediaID) }
        // A nested sequence nothing uses goes with its media item (never the one being edited).
        nested.removeAll { gone.contains($0.id) }
        // Their subclips and what the Project panel kept of them go too (Bins.swift).
        prunePanel()
        return unused
    }
}
