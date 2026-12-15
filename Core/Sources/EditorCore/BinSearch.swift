import Foundation

// Searching, filtering and sorting the Project panel, and where its items are used (Bins.swift has the model).
//
// - `panelItems()` gives every item (media items, then subclips) with what a list shows: kind, length, size, frame
//   rate, bin, label, rating, flag, notes, file details and how often the timelines use it.
// - `panelItems(matching:sortedBy:)` filters and sorts; `binContents(_:sortedBy:)` is one bin's list (its bins, smart
//   bins and items); `smartBinItems(_:)` what a smart bin shows now.
// - Usage counts every timeline: the main one and every nested and multicam sequence. A video's picture and its
//   linked sound count as one use. A subclip's uses are the clips of its media that show part of its range.
// - Call these on the whole project (`EditorModel.rootProject`), not on a view of a nested sequence
//   (`focused(on:)`), which doesn't have the main timeline.

/// What kind of thing an item is, for the panel's kind filter and icons.
public enum MediaCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case video, audio, picture
    /// A moving picture: an animated GIF, APNG or WebP.
    case gif
    /// A title or a graphic drawn by the app.
    case graphic
    case adjustment
    /// A nested or multicam sequence.
    case sequence

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .video: return "Video"
        case .audio: return "Audio"
        case .picture: return "Picture"
        case .gif: return "GIF"
        case .graphic: return "Graphic"
        case .adjustment: return "Adjustment layer"
        case .sequence: return "Sequence"
        }
    }

    public init(_ item: MediaItem) {
        switch item.kind {
        case .video: self = .video
        case .audio: self = .audio
        case .image: self = item.animation != nil ? .gif : .picture
        case .title: self = .graphic
        case .adjustment: self = .adjustment
        case .sequence: self = .sequence
        }
    }
}

/// Where a search looks.
public enum BinScope: Hashable, Codable, Sendable {
    /// The whole project.
    case everywhere
    /// Only what is directly in this bin (nil: at the top).
    case inside(UUID?)
    /// This bin and every bin inside it.
    case under(UUID)
}

public enum UsageFilter: String, Codable, CaseIterable, Sendable { case any, used, unused }

public enum PictureShape: String, Codable, CaseIterable, Sendable { case landscape, portrait, square }

/// A search of the Project panel. Every part left at its default lets everything through; the parts set must all
/// match. Saved in smart bins.
public struct MediaFilter: Hashable, Codable, Sendable {
    /// Words that must all be found (any case and accents) in the name, the notes, the codecs or the kind.
    public var text: String = ""
    /// Empty: every kind.
    public var categories: Set<MediaCategory> = []
    /// Length (pictures, titles and adjustment layers count as zero).
    public var minDuration: Time? = nil
    public var maxDuration: Time? = nil
    /// The picture's short side in pixels (720, 1080, 2160…): resolution without caring which way up.
    public var minShortSide: Int? = nil
    public var maxShortSide: Int? = nil
    public var shape: PictureShape? = nil
    /// Frames per second; items with no frame rate don't match when either is set.
    public var minFrameRate: Double? = nil
    public var maxFrameRate: Double? = nil
    public var usage: UsageFilter = .any
    /// Empty: any label or none.
    public var labels: Set<MediaLabel> = []
    /// At least this many stars.
    public var minRating: Int = 0
    /// Empty: any.
    public var flags: Set<MediaFlag> = []
    public var scope: BinScope = .everywhere
    /// Whether subclips are listed.
    public var includeSubclips: Bool = true

    public init(text: String = "", categories: Set<MediaCategory> = [], usage: UsageFilter = .any,
                scope: BinScope = .everywhere) {
        self.text = text; self.categories = categories; self.usage = usage; self.scope = scope
    }

    public static let all = MediaFilter()

    private enum CodingKeys: String, CodingKey {
        case text, categories, minDuration, maxDuration, minShortSide, maxShortSide, shape, minFrameRate, maxFrameRate
        case usage, labels, minRating, flags, scope, includeSubclips
    }

    // Smart bins saved by an older app open with the parts it didn't know left open.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        categories = try c.decodeIfPresent(Set<MediaCategory>.self, forKey: .categories) ?? []
        minDuration = try c.decodeIfPresent(Time.self, forKey: .minDuration)
        maxDuration = try c.decodeIfPresent(Time.self, forKey: .maxDuration)
        minShortSide = try c.decodeIfPresent(Int.self, forKey: .minShortSide)
        maxShortSide = try c.decodeIfPresent(Int.self, forKey: .maxShortSide)
        shape = try c.decodeIfPresent(PictureShape.self, forKey: .shape)
        minFrameRate = try c.decodeIfPresent(Double.self, forKey: .minFrameRate)
        maxFrameRate = try c.decodeIfPresent(Double.self, forKey: .maxFrameRate)
        usage = try c.decodeIfPresent(UsageFilter.self, forKey: .usage) ?? .any
        labels = try c.decodeIfPresent(Set<MediaLabel>.self, forKey: .labels) ?? []
        minRating = try c.decodeIfPresent(Int.self, forKey: .minRating) ?? 0
        flags = try c.decodeIfPresent(Set<MediaFlag>.self, forKey: .flags) ?? []
        scope = try c.decodeIfPresent(BinScope.self, forKey: .scope) ?? .everywhere
        includeSubclips = try c.decodeIfPresent(Bool.self, forKey: .includeSubclips) ?? true
    }

    /// Whether an item matches (`inScope` says whether it is where `scope` looks).
    public func matches(_ item: PanelItem, inScope: Bool) -> Bool {
        guard inScope, includeSubclips || !item.isSubclip else { return false }
        if !categories.isEmpty, !categories.contains(item.category) { return false }
        if let m = minDuration, item.duration < m { return false }
        if let m = maxDuration, item.duration > m { return false }
        let short = min(item.width, item.height)
        if minShortSide != nil || maxShortSide != nil || shape != nil {
            guard short > 0 else { return false }
            if let m = minShortSide, short < m { return false }
            if let m = maxShortSide, short > m { return false }
            if let shape {
                let actual: PictureShape = item.width == item.height ? .square : item.width > item.height ? .landscape : .portrait
                if actual != shape { return false }
            }
        }
        if minFrameRate != nil || maxFrameRate != nil {
            guard let fps = item.frameRate?.framesPerSecond else { return false }
            // A hair of slack: 29.97 asked as "at least 29.97" may be typed as 29.97.
            if let m = minFrameRate, fps < m - 0.005 { return false }
            if let m = maxFrameRate, fps > m + 0.005 { return false }
        }
        switch usage {
        case .any: break
        case .used: if item.usageCount == 0 { return false }
        case .unused: if item.usageCount > 0 { return false }
        }
        if !labels.isEmpty, !(item.label.map(labels.contains) ?? false) { return false }
        if item.rating < minRating { return false }
        if !flags.isEmpty, !flags.contains(item.flag) { return false }
        let words = text.split(whereSeparator: { $0.isWhitespace })
        if !words.isEmpty {
            let haystack = [item.name, item.notes, item.details?.videoCodec ?? "", item.details?.audioCodec ?? "",
                            item.category.title, item.isSubclip ? "subclip" : ""].joined(separator: "\n")
            for word in words where haystack.range(of: String(word), options: [.caseInsensitive, .diacriticInsensitive]) == nil {
                return false
            }
        }
        return true
    }
}

public enum MediaSortKey: String, Codable, CaseIterable, Sendable {
    case name, dateAdded, created, duration, kind, usage, rating, label, resolution, frameRate

    public var title: String {
        switch self {
        case .name: return "Name"
        case .dateAdded: return "Date added"
        case .created: return "Date created"
        case .duration: return "Duration"
        case .kind: return "Kind"
        case .usage: return "Usage"
        case .rating: return "Rating"
        case .label: return "Label"
        case .resolution: return "Resolution"
        case .frameRate: return "Frame rate"
        }
    }
}

public struct MediaSort: Hashable, Codable, Sendable {
    public var key: MediaSortKey = .name
    public var ascending: Bool = true

    public init(_ key: MediaSortKey = .name, ascending: Bool = true) { self.key = key; self.ascending = ascending }
}

/// One clip that uses an item, on any timeline.
public struct MediaPlacement: Hashable, Sendable {
    /// The nested or multicam sequence it is in; nil: the main timeline.
    public var sequenceID: UUID?
    public var trackID: UUID
    public var trackName: String
    public var trackKind: TrackKind
    public var clipID: UUID
    /// Where the clip is on its timeline.
    public var range: TimeRange
    /// The part of the media it plays.
    public var sourceRange: TimeRange
    public var linkID: UUID?
}

/// One line of the Project panel: a media item or a subclip with what a list shows of it.
public struct PanelItem: Identifiable, Hashable, Sendable {
    public var id: UUID
    /// The media item (a subclip's: the one it is part of).
    public var mediaID: UUID
    public var isSubclip: Bool
    public var name: String
    public var kind: MediaKind
    public var category: MediaCategory
    /// Its length (a subclip's: its range's); zero for pictures, titles and adjustment layers.
    public var duration: Time
    /// The part of its media it stands for (`Project.sourceRange(ofItem:)`): where a source viewer opens.
    public var sourceRange: TimeRange?
    public var width: Int
    public var height: Int
    public var frameRate: FrameRate?
    public var hasAudio: Bool
    public var bin: UUID?
    public var label: MediaLabel?
    public var rating: Int
    public var flag: MediaFlag
    public var notes: String
    /// A subclip's are its media's.
    public var details: MediaDetails?
    /// Uses on every timeline, a link group counting once.
    public var usageCount: Int
    /// The order items came into the project: media items in their order, then subclips in theirs.
    public var order: Int
}

/// What one bin shows.
public struct BinContents: Hashable, Sendable {
    public var bins: [Bin]
    public var smartBins: [SmartBin]
    public var items: [PanelItem]
}

extension Project {
    // MARK: Where used

    /// Every timeline: the one `tracks` holds (nil, or the nested sequence being edited), then each nested sequence.
    private var everyTimeline: [(sequence: UUID?, tracks: [Track])] {
        [(focusedSequence, tracks)] + nested.filter { $0.id != focusedSequence }.map { ($0.id, $0.tracks) }
    }

    /// Every clip on every timeline, by the media item it plays, in timeline order (main timeline first).
    public func mediaPlacements() -> [UUID: [MediaPlacement]] {
        var out: [UUID: [MediaPlacement]] = [:]
        for (seq, timeline) in everyTimeline {
            for track in timeline {
                for clip in track.clips {
                    out[clip.mediaID, default: []].append(
                        MediaPlacement(sequenceID: seq, trackID: track.id, trackName: track.name, trackKind: track.kind,
                                       clipID: clip.id, range: clip.range, sourceRange: clip.sourceRange,
                                       linkID: clip.linkID))
                }
            }
        }
        return out
    }

    /// The clips that use an item on any timeline: a media item's clips, or a subclip's (its media's clips that
    /// show part of its range). Empty for an unknown id.
    public func whereUsed(_ id: UUID) -> [MediaPlacement] { whereUsed(id, in: mediaPlacements()) }

    private func whereUsed(_ id: UUID, in placements: [UUID: [MediaPlacement]]) -> [MediaPlacement] {
        guard let sub = panel.subclip(id) else { return placements[id] ?? [] }
        return (placements[sub.mediaID] ?? []).filter { p in
            p.sourceRange.overlaps(sub.range) || (p.sourceRange.duration == .zero && sub.range.contains(p.sourceRange.start))
        }
    }

    /// How many times the timelines use an item, a link group (a picture and its sound) counting once.
    public func usageCount(_ id: UUID) -> Int { Project.count(whereUsed(id)) }

    private static func count(_ uses: [MediaPlacement]) -> Int {
        var groups = Set<String>(), count = 0
        for use in uses {
            if let link = use.linkID {
                if groups.insert("\(use.sequenceID?.uuidString ?? "")/\(link.uuidString)").inserted { count += 1 }
            } else {
                count += 1
            }
        }
        return count
    }

    // MARK: Listing

    /// Every item of the panel: media items in their order, then subclips in theirs.
    public func panelItems() -> [PanelItem] {
        let placements = mediaPlacements()
        let panel = self.panel
        let entries = Dictionary(panel.entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let bins = Set(panel.bins.map(\.id))
        func place(_ id: UUID) -> UUID? { entries[id]?.bin.flatMap { bins.contains($0) ? $0 : nil } }
        var out: [PanelItem] = []
        for (i, item) in media.enumerated() {
            let e = entries[item.id]
            out.append(PanelItem(id: item.id, mediaID: item.id, isSubclip: false, name: item.name, kind: item.kind,
                                 category: MediaCategory(item), duration: item.hasNoLength ? .zero : item.duration,
                                 sourceRange: sourceRange(ofItem: item.id), width: item.width, height: item.height,
                                 frameRate: item.frameRate, hasAudio: item.hasAudio, bin: place(item.id),
                                 label: e?.label, rating: e?.rating ?? 0, flag: e?.flag ?? .none, notes: e?.notes ?? "",
                                 details: e?.details, usageCount: Project.count(placements[item.id] ?? []), order: i))
        }
        for (i, sub) in panel.subclips.enumerated() {
            guard let item = mediaItem(sub.mediaID) else { continue }
            let e = entries[sub.id]
            let range = sourceRange(ofItem: sub.id)
            out.append(PanelItem(id: sub.id, mediaID: item.id, isSubclip: true, name: sub.name, kind: item.kind,
                                 category: MediaCategory(item), duration: range?.duration ?? .zero, sourceRange: range,
                                 width: item.width, height: item.height, frameRate: item.frameRate,
                                 hasAudio: item.hasAudio, bin: place(sub.id), label: e?.label, rating: e?.rating ?? 0,
                                 flag: e?.flag ?? .none, notes: e?.notes ?? "", details: subclipDetails(entries[item.id]?.details, e),
                                 usageCount: Project.count(whereUsed(sub.id, in: placements)), order: media.count + i))
        }
        return out
    }

    /// A subclip shows its media's file details, with its own date added.
    private func subclipDetails(_ media: MediaDetails?, _ own: PanelEntry?) -> MediaDetails? {
        guard let added = own?.details?.added else { return media.map { var d = $0; d.added = nil; return d } }
        var d = media ?? MediaDetails()
        d.added = added
        return d
    }

    public func panelItem(_ id: UUID) -> PanelItem? { panelItems().first { $0.id == id } }

    /// Whether an item in `bin` is where `scope` looks.
    public func binScope(_ scope: BinScope, holds bin: UUID?) -> Bool {
        switch scope {
        case .everywhere: return true
        case .inside(let b): return bin == b
        case .under(let b): return panel.bin(bin, isInside: b)
        }
    }

    /// The items that match a search, in order.
    public func panelItems(matching filter: MediaFilter, sortedBy sort: MediaSort = MediaSort()) -> [PanelItem] {
        Project.sorted(panelItems().filter { filter.matches($0, inScope: binScope(filter.scope, holds: $0.bin)) }, by: sort)
    }

    /// What a smart bin shows now (empty for an unknown one).
    public func smartBinItems(_ id: UUID) -> [PanelItem] {
        guard let s = panel.smartBin(id) else { return [] }
        return panelItems(matching: s.filter, sortedBy: s.sort)
    }

    /// One bin's list (nil: the top): its bins and smart bins by name, and the items directly in it, sorted.
    public func binContents(_ bin: UUID?, sortedBy sort: MediaSort = MediaSort()) -> BinContents {
        func byName<T>(_ a: T, _ b: T, _ name: (T) -> String) -> Bool {
            name(a).compare(name(b), options: [.caseInsensitive, .numeric]) == .orderedAscending
        }
        let p = panel
        let valid = bin.map { p.bin($0) != nil } ?? true
        guard valid else { return BinContents(bins: [], smartBins: [], items: []) }
        return BinContents(
            bins: p.bins.filter { ($0.parent.flatMap { p.bin($0) != nil ? $0 : nil }) == bin }.sorted { byName($0, $1, \.name) },
            smartBins: p.smartBins.filter { ($0.parent.flatMap { p.bin($0) != nil ? $0 : nil }) == bin }.sorted { byName($0, $1, \.name) },
            items: Project.sorted(panelItems().filter { $0.bin == bin }, by: sort))
    }

    // MARK: Sorting

    /// Items in an order; ties go by name, then by the order they came in.
    public static func sorted(_ items: [PanelItem], by sort: MediaSort) -> [PanelItem] {
        func name(_ a: PanelItem, _ b: PanelItem) -> ComparisonResult {
            a.name.compare(b.name, options: [.caseInsensitive, .numeric, .diacriticInsensitive])
        }
        func compare<T: Comparable>(_ x: T, _ y: T) -> ComparisonResult {
            x < y ? .orderedAscending : x > y ? .orderedDescending : .orderedSame
        }
        func key(_ a: PanelItem, _ b: PanelItem) -> ComparisonResult {
            switch sort.key {
            case .name: return name(a, b)
            // Items from before dates were kept come first, in the order they came in.
            case .dateAdded:
                return compare(a.details?.added ?? .distantPast, b.details?.added ?? .distantPast)
            case .created:
                return compare(a.details?.created ?? .distantPast, b.details?.created ?? .distantPast)
            case .duration: return compare(a.duration, b.duration)
            case .kind:
                let all = MediaCategory.allCases
                return compare(all.firstIndex(of: a.category)!, all.firstIndex(of: b.category)!)
            case .usage: return compare(a.usageCount, b.usageCount)
            case .rating: return compare(a.rating, b.rating)
            case .label:
                // Unlabelled last.
                let all = MediaLabel.allCases
                return compare(a.label.flatMap(all.firstIndex(of:)) ?? all.count, b.label.flatMap(all.firstIndex(of:)) ?? all.count)
            case .resolution: return compare(a.width * a.height, b.width * b.height)
            case .frameRate: return compare(a.frameRate?.framesPerSecond ?? 0, b.frameRate?.framesPerSecond ?? 0)
            }
        }
        return items.sorted { a, b in
            var r = key(a, b)
            if !sort.ascending { r = r == .orderedAscending ? .orderedDescending : r == .orderedDescending ? .orderedAscending : r }
            if r == .orderedSame, sort.key != .name { r = name(a, b) }
            if r == .orderedSame { return a.order < b.order }
            return r == .orderedAscending
        }
    }
}
