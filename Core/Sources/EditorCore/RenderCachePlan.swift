import Foundation

// The render cache (like Premiere's "Render In to Out"): heavy stretches of the timeline are drawn ahead of time,
// in the background, into small video files that the preview then plays as one plain picture. This file is the
// pure part: cutting the timeline into cache units, naming each one by everything that decides its picture (a
// content hash), guessing how heavy each one is to draw live, and what the coloured bar over the timeline shows.
// The files, the rendering and the playing are the engine's (App/Sources/Engine/RenderCache/).

/// What the render bar shows for a stretch of the timeline.
public enum RenderStatus: String, Hashable, Codable, Sendable {
    /// Light enough to draw live: no bar (or a neutral one).
    case none
    /// Heavy and not rendered: the preview may stutter here (Premiere's red).
    case unrendered
    /// Being rendered right now.
    case rendering
    /// A rendered file plays here (Premiere's green).
    case rendered
}

/// One coloured stretch of the render bar over the timeline. Neighbouring units with the same status are one.
public struct RenderBarSegment: Hashable, Sendable {
    public var range: TimeRange
    public var status: RenderStatus

    public init(range: TimeRange, status: RenderStatus) { self.range = range; self.status = status }
}

/// What the cached files are made at. Anything here that changes changes every unit's hash.
public struct RenderCacheSettings: Hashable, Codable, Sendable {
    /// The size the files are drawn at (the preview's, not the project's).
    public var width: Int
    public var height: Int
    /// Longer stretches with the same clips are cut into units of at most this length (on frames), so an edit
    /// late in a long clip doesn't throw away all of it, and rendering can stop and start often.
    public var maxUnitDuration: Time
    /// Anything else that changes how frames are drawn (the renderer's version, the app's build): files made with
    /// another salt are never played.
    public var salt: String

    public static let defaultUnitDuration = Time(seconds: 5)

    public init(width: Int, height: Int, maxUnitDuration: Time = RenderCacheSettings.defaultUnitDuration, salt: String = "") {
        self.width = width; self.height = height; self.maxUnitDuration = maxUnitDuration; self.salt = salt
    }

    /// The files' size for a project: the project's size times `scale`, its long side at most `maxLongSide`,
    /// even sides (video is made of 2×2 colour blocks), at least 16 pixels and never above the project's.
    public static func fileSize(projectWidth: Int, projectHeight: Int, scale: Double,
                                maxLongSide: Int = 1920) -> (width: Int, height: Int) {
        let w = Double(max(projectWidth, 1)), h = Double(max(projectHeight, 1))
        var s = scale.isFinite && scale > 0 ? min(scale, 1) : 1
        let longSide = max(w, h)
        if longSide * s > Double(maxLongSide) { s = Double(maxLongSide) / longSide }
        func side(_ v: Double, _ limit: Int) -> Int {
            let even = Int((v * s / 2).rounded()) * 2
            return min(max(16, even), max(limit - limit % 2, 2))
        }
        return (side(w, projectWidth), side(h, projectHeight))
    }
}

/// A stretch of the timeline that is rendered (and played back) as one file.
public struct RenderUnit: Hashable, Sendable {
    public var range: TimeRange
    /// Everything that decides the stretch's picture, as 64 hex digits (`RenderCachePlan.hash`). Two units with the
    /// same hash look the same frame for frame, wherever they are on the timeline: a file made for one plays for both.
    public var hash: String
    /// How heavy it is to draw live (`RenderCachePlan.cost`): about 1 for one plain video.
    public var cost: Double
    /// No picture at all (a gap).
    public var isEmpty: Bool

    public init(range: TimeRange, hash: String, cost: Double, isEmpty: Bool = false) {
        self.range = range; self.hash = hash; self.cost = cost; self.isEmpty = isEmpty
    }

    /// Heavy enough that it is worth rendering (Premiere's red bar when not rendered).
    public var needsRender: Bool { cost >= RenderCachePlan.renderThreshold }

    public func status(rendered: Set<String>, rendering: Set<String>) -> RenderStatus {
        if rendered.contains(hash) { return .rendered }
        if rendering.contains(hash) { return .rendering }
        return needsRender ? .unrendered : .none
    }
}

/// A cached file on the disk, for choosing which to delete when the cache is over its limit.
public struct RenderFileInfo: Hashable, Sendable {
    /// Unique among all files (the engine uses its path).
    public var id: String
    public var bytes: Int64
    public var lastUsed: Date

    public init(id: String, bytes: Int64, lastUsed: Date) { self.id = id; self.bytes = bytes; self.lastUsed = lastUsed }
}

public enum RenderCachePlan {
    /// Units at or above this cost are worth rendering. One plain video is 1; background removal, motion blur at
    /// its higher qualities, optical-flow slow motion, stabilisation over a picture, or four layers reach it.
    public static let renderThreshold = 4.0
    /// Raised whenever what goes into a hash changes, so files named the old way are never played.
    static let version = 1

    // MARK: Units

    /// The timeline cut into cache units: each render segment (`RenderPlan.videoSegments`), longer ones cut every
    /// `maxUnitDuration` counted from the segment's start (a gap stays whole), so a stretch that moves along the
    /// timeline keeps its cuts and its hashes. Covers the timeline from zero to its end without holes, in time order.
    /// `hashing`: only units whose range it accepts get their hash worked out (the others have ""), for a quick
    /// look at a few stretches while a drag goes on.
    public static func units(_ project: Project, settings: RenderCacheSettings,
                             hashing: ((TimeRange) -> Bool)? = nil) -> [RenderUnit] {
        let frame = project.settings.frameRate.frame
        let step = Time(flicks: max(frame.flicks, settings.maxUnitDuration.flicks / frame.flicks * frame.flicks))
        var out: [RenderUnit] = []
        // Project-wide, so worked out once rather than for every unit.
        let pipeline = project.colorPipeline()
        for segment in RenderPlan.videoSegments(project) where segment.range.duration > .zero {
            let cost = self.cost(segment, in: project)
            var at = segment.range.start
            // A gap is one unit, however long: there is nothing in it to render.
            let step = segment.layers.isEmpty ? segment.range.duration : step
            while at < segment.range.end {
                let end = min(segment.range.end, at + step)
                let range = TimeRange(start: at, end: end)
                let named = hashing?(range) ?? true
                out.append(RenderUnit(range: range,
                                      hash: named ? memoHash(segment, range: range, in: project, settings: settings,
                                                             pipeline: pipeline) : "",
                                      cost: cost, isEmpty: segment.layers.isEmpty))
                at = end
            }
        }
        return out
    }

    /// The units that overlap a stretch of the timeline (`Project.inPoint`…`outPoint` for "Render In to Out").
    public static func units(_ units: [RenderUnit], overlapping range: TimeRange) -> [RenderUnit] {
        units.filter { $0.range.overlaps(range) }
    }

    // MARK: The render bar

    /// The bar over the timeline: each unit's status, neighbours with the same status joined.
    public static func bar(_ units: [RenderUnit], rendered: Set<String>, rendering: Set<String>) -> [RenderBarSegment] {
        var out: [RenderBarSegment] = []
        for unit in units {
            let status = unit.status(rendered: rendered, rendering: rendering)
            if let last = out.last, last.status == status, last.range.end == unit.range.start {
                out[out.count - 1].range = TimeRange(start: last.range.start, end: unit.range.end)
            } else {
                out.append(RenderBarSegment(range: unit.range, status: status))
            }
        }
        return out
    }

    // MARK: What to render next

    /// The units still to render, the most wanted first: the one under the playhead, then those ahead of it by
    /// how near they are, then those behind it. Only units that need rendering (`all`: every unit with a picture,
    /// as for "Render All" on light stretches too), none already rendered, each hash once. `within`: only these.
    public static func queue(_ units: [RenderUnit], playhead: Time, rendered: Set<String>, within: TimeRange? = nil,
                             all: Bool = false) -> [RenderUnit] {
        var seen = rendered
        var picked: [(key: (Int, Int64), unit: RenderUnit)] = []
        let ordered = units.sorted { priority($0, playhead) < priority($1, playhead) }
        for unit in ordered {
            guard all ? !unit.isEmpty : unit.needsRender else { continue }
            if let within, !unit.range.overlaps(within) { continue }
            guard seen.insert(unit.hash).inserted else { continue }
            picked.append((priority(unit, playhead), unit))
        }
        return picked.map(\.unit)
    }

    private static func priority(_ unit: RenderUnit, _ playhead: Time) -> (Int, Int64) {
        if unit.range.end > playhead { return (0, max(0, (unit.range.start - playhead).flicks)) }
        return (1, (playhead - unit.range.end).flicks)
    }

    // MARK: Keeping the cache small

    /// The files to delete so the cache is at most `limit` bytes: the ones used longest ago first, never one in
    /// `keep` (the open project's units, for instance) even if those alone are over the limit.
    public static func evictions(_ files: [RenderFileInfo], limit: Int64, keep: Set<String> = []) -> [String] {
        var total = files.reduce(Int64(0)) { $0 + max(0, $1.bytes) }
        guard total > limit else { return [] }
        var out: [String] = []
        for file in files.sorted(by: { ($0.lastUsed, $0.id) < ($1.lastUsed, $1.id) }) where !keep.contains(file.id) {
            guard total > limit else { break }
            out.append(file.id)
            total -= max(0, file.bytes)
        }
        return out
    }

    // MARK: How heavy

    /// About how much drawing a segment takes, one plain video being 1. A guess from the kinds of work in it, not
    /// a measurement: what the bar and "needs render" go by.
    public static func cost(_ segment: RenderSegment, in project: Project) -> Double {
        segment.layers.reduce(0) { $0 + cost($1, in: project) }
    }

    static func cost(_ layer: RenderSegment.Layer, in project: Project) -> Double {
        let clip = layer.clip
        var c: Double
        switch project.mediaItem(clip.mediaID)?.kind {
        case .video?: c = 1
        case .image?: c = project.mediaItem(clip.mediaID)?.animation?.isAnimated == true ? 0.6 : 0.3
        case .title?: c = clip.graphic != nil ? 0.6 : 0.5
        case .adjustment?: c = 0.2
        case .sequence?: c = 0.5 + (layer.nested ?? []).reduce(0) { $0 + cost($1, in: project) }
        case .audio?, nil: return 0
        }
        for effect in clip.effects where effect.enabled { c += cost(effect) }
        if clip.stabilization != nil { c += 3 }
        if slowsMedia(clip) {
            switch clip.slowMotionQuality {
            case .opticalFlow: c += 6
            case .frameBlending: c += 1.5
            case .frameSampling: break
            }
        }
        if clip.reversed { c += 0.5 }
        if !clip.color.isIdentity { c += clip.color.lut != nil ? 0.8 : 0.4 }
        c += 0.5 * Double(clip.masks.count)
        if clip.blendMode != .normal { c += 0.3 }
        if layer.transition != nil { c += 1 }
        return c
    }

    static func cost(_ effect: Effect) -> Double {
        switch effect.kind {
        case .removeBackground: return 6
        case .motionBlur:
            // Quality 1 follows only the clip's own movement; 2 and 3 measure movement in the picture (optical flow).
            switch highest(effect.parameters["quality"]) ?? 2 {
            case ..<1.5: return 1.5
            case ..<2.5: return 4
            default: return 8
            }
        case .radialBlur, .glow, .outlineGlow: return 1.5
        case .radiantGlow: return 2.5
        case .gaussianBlur, .directionalBlur, .lensDistortion, .kaleidoscope: return 1
        case .chromaKey, .glitch, .vhs, .rgbSplit: return 0.8
        case .filmGrain: return 0.5
        case .unsupported: return 0
        default: return 0.3
        }
    }

    private static func highest(_ a: Animatable?) -> Double? {
        guard let a else { return nil }
        return ([a.value] + a.keyframes.map(\.value)).max()
    }

    /// Plays slower than its media somewhere: where slow-motion quality makes frames up.
    static func slowsMedia(_ clip: Clip) -> Bool {
        if clip.freeze { return false }
        if let ramp = clip.speedRamp, !ramp.isEmpty { return ramp.contains { $0.speed < 1 } }
        return clip.speed < 1
    }

    // MARK: The content hash

    /// The unit's name: SHA-256 of everything that decides its picture, and nothing else. Its clips' settings,
    /// effects, colour, masks, transforms, stabilisation, transitions and blend modes; their keyframes near the
    /// unit (in the media time it shows, the neighbours that shape the curve included); which media and which part
    /// of it; the project's size and frame rate; the files' size and `salt`. Times are counted from the unit's
    /// start, so a stretch that moves keeps its name; only a unit with a transition in it (some transitions draw
    /// by the timeline's own time) is tied to where it is. Clip ids, sound settings, names and markers are left out.
    public static func hash(_ segment: RenderSegment, range: TimeRange, in project: Project,
                            settings: RenderCacheSettings) -> String {
        SHA256Digest.hex(fingerprint(segment, range: range, in: project, settings: settings))
    }

    /// `hash`, remembered: the same unit (the same clips, range, media, project size and rate, colour pipeline and
    /// settings: everything `fingerprint` reads) gets the hash it got before without its JSON being made again.
    /// Working out every unit's hash costs tens to hundreds of milliseconds on a long timeline, and the engine asks
    /// for the units after every edit (the render bar, the preview's build); an edit changes only a few of them.
    static func memoHash(_ segment: RenderSegment, range: TimeRange, in project: Project, settings: RenderCacheSettings,
                         pipeline: ColorPipeline) -> String {
        var media: [MediaItem?] = []
        func collect(_ layers: [RenderSegment.Layer]) {
            for layer in layers {
                media.append(project.mediaItem(layer.clip.mediaID))
                if let nested = layer.nested { collect(nested) }
            }
        }
        collect(segment.layers)
        let key = HashMemo.Key(layers: segment.layers, range: range, settings: settings, project: project.settings,
                               pipeline: pipeline, media: media)
        if let known = HashMemo.shared.hash(for: key) { return known }
        let made = SHA256Digest.hex(fingerprint(segment, range: range, in: project, settings: settings, pipeline: pipeline))
        HashMemo.shared.keep(made, for: key)
        return made
    }

    /// Release retained clip and media snapshots under memory pressure.
    public static func discardCachedHashes() { HashMemo.shared.clear() }

    /// Unit hashes already worked out (`memoHash`). Safe from any thread: the units are worked out on the main
    /// thread and, during a drag, on the timeline-build queue.
    final class HashMemo: @unchecked Sendable {
        static let shared = HashMemo()
        /// Every input of `fingerprint`, as it was.
        struct Key: Hashable {
            let layers: [RenderSegment.Layer]
            let range: TimeRange
            let settings: RenderCacheSettings
            let project: ProjectSettings
            let pipeline: ColorPipeline
            let media: [MediaItem?]
        }
        // A fixed table bounds retention. Replace just one entry on collision so that an edit
        // never drops the entire timeline or releases thousands of clips under the lock.
        private static let capacity = 4096
        private let lock = NSLock()
        private var entries = [(Key, String)?](repeating: nil, count: capacity)

        func clear() {
            var empty = [(Key, String)?](repeating: nil, count: Self.capacity)
            lock.withLock { swap(&entries, &empty) }
        }

        func hash(for key: Key) -> String? {
            let slot = key.hashValue & (Self.capacity - 1)
            let entry = lock.withLock { entries[slot] }
            guard let (saved, value) = entry, saved == key else { return nil }
            return value
        }

        func keep(_ hash: String, for key: Key) {
            let slot = key.hashValue & (Self.capacity - 1)
            lock.withLock { entries[slot] = (key, hash) }
        }
    }

    /// What `hash` digests: canonical JSON (sorted keys). Internal so tests can show what differs.
    static func fingerprint(_ segment: RenderSegment, range: TimeRange, in project: Project,
                            settings: RenderCacheSettings) -> Data {
        fingerprint(segment, range: range, in: project, settings: settings, pipeline: project.colorPipeline())
    }

    static func fingerprint(_ segment: RenderSegment, range: TimeRange, in project: Project,
                            settings: RenderCacheSettings, pipeline: ColorPipeline) -> Data {
        let rate = project.settings.frameRate
        let frame = rate.frame.flicks
        var root: [String: Any] = [
            "v": version,
            "salt": settings.salt,
            "file": [settings.width, settings.height],
            "project": [project.settings.width, project.settings.height],
            "rate": [rate.numerator, rate.denominator],
            "length": range.duration.flicks,
            // Where the unit starts within a frame: frames are drawn on the timeline's frame grid.
            "phase": ((range.start.flicks % frame) + frame) % frame,
        ]
        if segment.layers.contains(where: hasTransition) { root["at"] = range.start.flicks }
        // HDR, or HDR clips drawn by the engine's own tone mapping, draw differently (left out for SDR, so the
        // names of units made before HDR stay the same).
        if pipeline != .sdr { root["color"] = pipeline.key }
        root["layers"] = segment.layers.map { layerPrint($0, range: range, project: project) }
        return (try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])) ?? Data()
    }

    private static func hasTransition(_ layer: RenderSegment.Layer) -> Bool {
        layer.transition != nil || (layer.nested ?? []).contains(where: hasTransition)
    }

    private static func layerPrint(_ layer: RenderSegment.Layer, range: TimeRange, project: Project) -> [String: Any] {
        let item = project.mediaItem(layer.clip.mediaID)
        var out: [String: Any] = ["clip": clipPrint(layer.clip, item: item, range: range, frame: project.settings.frameRate.frame)]
        if let item { out["media"] = mediaPrint(item) }
        if layer.isAdjustment { out["adjustment"] = true }
        if let t = layer.transition {
            out["transition"] = [
                "kind": t.kind.rawValue,
                "role": t.role == .incoming ? "in" : "out",
                "start": (t.window.start - range.start).flicks,
                "end": (t.window.end - range.start).flicks,
                "easing": json(t.easing),
            ] as [String: Any]
        }
        if let nested = layer.nested { out["nested"] = nested.map { layerPrint($0, range: range, project: project) } }
        return out
    }

    /// The media file as far as its picture goes: not its name.
    private static func mediaPrint(_ item: MediaItem) -> [String: Any] {
        var out: [String: Any] = [
            "id": item.id.uuidString, "kind": item.kind.rawValue, "file": item.fileName,
            "duration": item.duration.flicks, "size": [item.width, item.height],
        ]
        if let rate = item.frameRate { out["rate"] = [rate.numerator, rate.denominator] }
        if let animation = item.animation { out["animation"] = json(animation) }
        return out
    }

    /// The clip as its picture sees it over the unit.
    private static func clipPrint(_ clip: Clip, item: MediaItem?, range: TimeRange, frame: Time) -> Any {
        guard var out = json(clip) as? [String: Any] else { return [:] }
        // Only the sound and the clip's identity: no part of the picture.
        for key in ["id", "volume", "muted", "audioEffects", "linkID",
                    // How it takes over from the clip before: the played transition (`layer.transition`) says that.
                    "transitionIn"] {
            out[key] = nil
        }
        if var keyframes = out["keyframes"] as? [String: Any] {
            keyframes["volume"] = nil
            out["keyframes"] = keyframes
        }
        // The ids of its effects, masks and shapes only tell them apart for editing (a LUT's id names the look,
        // so that one stays); the stabilisation's analysis id names its data, the clip it was made for doesn't.
        func withoutIDs(_ list: Any?) -> Any? {
            (list as? [[String: Any]])?.map { var e = $0; e["id"] = nil; return e }
        }
        out["effects"] = withoutIDs(out["effects"])
        out["masks"] = withoutIDs(out["masks"])
        if var graphic = out["graphic"] as? [String: Any] {
            graphic["shapes"] = withoutIDs(graphic["shapes"]) ?? graphic["shapes"]
            out["graphic"] = graphic
        }
        if var stabilization = out["stabilization"] as? [String: Any] {
            stabilization["clipID"] = nil
            out["stabilization"] = stabilization
        }
        // A plain moving or still picture shows its media by a straight line from timeline to media time: that
        // line over the unit is all that counts, not where the clip starts or ends (a razor cut through it, or a
        // trim of its far end, changes nothing here). Fades, titles, graphics, compound clips, moving pictures and
        // remapped clips use the clip's own start or length, so those stay, counted from the unit's start.
        let kind = item?.kind
        let linear = !clip.isRemapped && clip.fadeIn == .zero && clip.fadeOut == .zero
            && (kind == .video || kind == .adjustment || (kind == .image && item?.animation == nil))
        if linear {
            out["start"] = nil; out["duration"] = nil; out["sourceStart"] = nil
            out["sourceAtUnit"] = clip.sourceTime(at: range.start).flicks
        } else {
            out["start"] = (clip.start - range.start).flicks
        }
        // Keyframes are in media time: only those that shape the values shown over the unit (a little either side
        // too, for motion blur's shutter and the frame before) count. A remapped clip keeps them all.
        if !clip.isRemapped {
            let margin = Time(flicks: 2 * frame.flicks).scaled(by: max(1, abs(clip.speed)))
            let a = clip.sourceTime(at: range.start), b = clip.sourceTime(at: range.end)
            let low = min(a, b) - margin, high = max(a, b) + margin
            return trimKeyframes(out, low: low.flicks, high: high.flicks)
        }
        return out
    }

    /// Every list of keyframes in a JSON tree (an array of `Keyframe`s: objects with only `time`, `value`,
    /// `easing` and the graph's `temporal` and `spatial`, whose automatic handles are worked out when edited) cut down to the ones inside low…high and the nearest one on each side: the values inside depend
    /// on nothing else (`Keyframe.value`).
    static func trimKeyframes(_ node: Any, low: Int64, high: Int64) -> Any {
        if let dict = node as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict { out[k] = trimKeyframes(v, low: low, high: high) }
            return out
        }
        guard let list = node as? [Any] else { return node }
        let times: [Int64]? = {
            var t: [Int64] = []
            for element in list {
                guard let d = element as? [String: Any], d["value"] != nil, let time = d["time"] as? NSNumber,
                      Set(d.keys).isSubset(of: ["time", "value", "easing", "temporal", "spatial"]) else { return nil }
                t.append(time.int64Value)
            }
            return t
        }()
        guard let times, !times.isEmpty else { return list.map { trimKeyframes($0, low: low, high: high) } }
        let before = times.lastIndex { $0 < low }
        let after = times.firstIndex { $0 > high }
        var kept: [Any] = []
        for (i, t) in times.enumerated() where (t >= low && t <= high) || i == before || i == after {
            kept.append(list[i])
        }
        return kept
    }

    /// A value as a JSON tree (the way it is saved).
    private static func json<T: Encodable>(_ value: T) -> Any {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode([value]),
              let array = try? JSONSerialization.jsonObject(with: data) as? [Any], let first = array.first else { return NSNull() }
        return first
    }
}
