import Foundation

// The Project panel (as in Premiere): bins (folders, nested), colour labels, ratings and favourites, notes,
// subclips and smart bins (saved searches). Everything here is organisation only: no edit here changes what plays,
// and clips on the timelines never point at a bin, an entry or a subclip.
//
// - Stored in `Project.panel` (`ProjectPanel`), saved under "panel" only once something is in it. Older files have
//   none: all their media is at the top (the root, bin id nil).
// - An *item* of the panel is a media item (a file, a title, an adjustment layer, a nested or multicam sequence) or
//   a subclip; both are named by their id. Bins and smart bins are not items; they hold items.
// - What the panel knows of an item is its `PanelEntry` (bin, label, rating, flag, notes, file details), kept only
//   for items that have one. Ids that are no longer in the project are ignored and dropped by the next edit that
//   removes media (`prunePanel`).
// - A subclip is a named part (in and out, in the file's own time) of a video, sound or sequence item. It is its
//   own source in the panel; placing it makes an ordinary clip of its media item with the subclip's range
//   (`insert(item:)`, `sourceEdit(item:)`). The clip doesn't remember the subclip: changing or deleting the subclip
//   leaves every clip as it is. A subclip's uses are the clips of its media showing part of its range.
// - Removing a bin puts what was in it (items, bins, smart bins) in its parent.
// - Every edit throws `BinError` (or `EditError.noSuchMedia` / `.outOfRange` / `.wrongTrackKind`) and changes
//   nothing when it can't be done. Search, sort and usage are in BinSearch.swift.
//
// For tools that make bins and subclips by themselves (scene detection, a shot list): `makeSubclips(of:ranges:
// names:inNewBin:)` makes many in one step, optionally in a new bin.

public enum BinError: Error, Equatable {
    case noSuchBin
    /// No media item or subclip with that id.
    case noSuchItem
    /// A bin can't go inside itself or one of its own bins.
    case wouldContainItself
    /// Media that a timeline uses can't be taken out of the project here.
    case inUse
    /// A nested sequence that is being edited can't be taken out.
    case sequenceOpen
}

/// A colour label, Premiere's sixteen.
public enum MediaLabel: String, Codable, CaseIterable, Identifiable, Sendable {
    case violet, iris, caribbean, lavender, cerulean, forest, rose, mango
    case purple, blue, teal, magenta, tan, green, brown, yellow

    public var id: String { rawValue }
    public var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }

    /// The label's colour, sRGB 0…1.
    public var rgb: (red: Double, green: Double, blue: Double) {
        let hex: UInt32
        switch self {
        case .violet: hex = 0xA990DD
        case .iris: hex = 0x7F8FE6
        case .caribbean: hex = 0x1DCB9E
        case .lavender: hex = 0xE384E3
        case .cerulean: hex = 0x1E9FD8
        case .forest: hex = 0x4D9A3A
        case .rose: hex = 0xF25C84
        case .mango: hex = 0xF7A425
        case .purple: hex = 0x7E2FCF
        case .blue: hex = 0x3355E6
        case .teal: hex = 0x26A69A
        case .magenta: hex = 0xD3289C
        case .tan: hex = 0xCFB08A
        case .green: hex = 0x3FB548
        case .brown: hex = 0x8E5A2B
        case .yellow: hex = 0xE8D43A
        }
        return (Double(hex >> 16 & 0xFF) / 255, Double(hex >> 8 & 0xFF) / 255, Double(hex & 0xFF) / 255)
    }
}

/// A pick or a reject, beside the star rating.
public enum MediaFlag: String, Codable, CaseIterable, Sendable {
    case none, favorite, reject

    public var title: String {
        switch self {
        case .none: return "None"
        case .favorite: return "Favourite"
        case .reject: return "Reject"
        }
    }
}

/// What was read from an item's file (the engine fills it in after import and for older projects).
public struct MediaDetails: Hashable, Codable, Sendable {
    /// When the item came into the project (its copy in the project's media folder was made).
    public var added: Date?
    /// When the picture or video was taken (the file's own creation date), if it says.
    public var created: Date?
    /// "H.264", "HEVC", "ProRes 422", "AAC"… (`MediaCodecName`); nil when there is none or it isn't known.
    public var videoCodec: String?
    public var audioCodec: String?

    public init(added: Date? = nil, created: Date? = nil, videoCodec: String? = nil, audioCodec: String? = nil) {
        self.added = added; self.created = created; self.videoCodec = videoCodec; self.audioCodec = audioCodec
    }
}

/// A folder of the Project panel.
public struct Bin: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var name: String
    /// The bin it is in; nil: at the top.
    public var parent: UUID?
    public var label: MediaLabel?

    public init(id: UUID = UUID(), name: String, parent: UUID? = nil, label: MediaLabel? = nil) {
        self.id = id; self.name = name; self.parent = parent; self.label = label
    }
}

/// A saved search, shown as a bin whose contents are whatever matches it now.
public struct SmartBin: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var name: String
    /// The bin it is shown in; nil: at the top.
    public var parent: UUID?
    public var filter: MediaFilter
    public var sort: MediaSort

    public init(id: UUID = UUID(), name: String, parent: UUID? = nil, filter: MediaFilter, sort: MediaSort = MediaSort()) {
        self.id = id; self.name = name; self.parent = parent; self.filter = filter; self.sort = sort
    }
}

/// A named part of a media item, in the item's own time, used as a source of its own.
public struct Subclip: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    /// The video, sound or sequence item it is part of.
    public var mediaID: UUID
    public var name: String
    /// In the media item's time: `start` is its in, `end` its out (the first moment not in it).
    public var range: TimeRange

    public init(id: UUID = UUID(), mediaID: UUID, name: String, range: TimeRange) {
        self.id = id; self.mediaID = mediaID; self.name = name; self.range = range
    }
}

/// What the panel knows of one item (media item or subclip). Kept only when something is set.
public struct PanelEntry: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    /// The bin it is in; nil: at the top.
    public var bin: UUID?
    public var label: MediaLabel?
    /// Stars, 0…5.
    public var rating: Int = 0
    public var flag: MediaFlag = .none
    public var notes: String = ""
    public var details: MediaDetails?

    public init(id: UUID) { self.id = id }

    var isEmpty: Bool { bin == nil && label == nil && rating == 0 && flag == .none && notes.isEmpty && details == nil }

    private enum CodingKeys: String, CodingKey { case id, bin, label, rating, flag, notes, details }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        bin = try c.decodeIfPresent(UUID.self, forKey: .bin)
        label = try c.decodeIfPresent(MediaLabel.self, forKey: .label)
        rating = try c.decodeIfPresent(Int.self, forKey: .rating) ?? 0
        flag = try c.decodeIfPresent(MediaFlag.self, forKey: .flag) ?? .none
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        details = try c.decodeIfPresent(MediaDetails.self, forKey: .details)
    }
}

/// The Project panel's organisation (`Project.panel`).
public struct ProjectPanel: Hashable, Codable, Sendable {
    public var bins: [Bin] = []
    public var smartBins: [SmartBin] = []
    /// In the order they were made.
    public var subclips: [Subclip] = []
    public var entries: [PanelEntry] = []

    public init() {}

    public var isEmpty: Bool { bins.isEmpty && smartBins.isEmpty && subclips.isEmpty && entries.isEmpty }

    public func bin(_ id: UUID) -> Bin? { bins.first { $0.id == id } }
    public func smartBin(_ id: UUID) -> SmartBin? { smartBins.first { $0.id == id } }
    public func subclip(_ id: UUID) -> Subclip? { subclips.first { $0.id == id } }
    public func entry(_ id: UUID) -> PanelEntry? { entries.first { $0.id == id } }

    private enum CodingKeys: String, CodingKey { case bins, smartBins, subclips, entries }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bins = try c.decodeIfPresent([Bin].self, forKey: .bins) ?? []
        smartBins = try c.decodeIfPresent([SmartBin].self, forKey: .smartBins) ?? []
        subclips = try c.decodeIfPresent([Subclip].self, forKey: .subclips) ?? []
        entries = try c.decodeIfPresent([PanelEntry].self, forKey: .entries) ?? []
    }

    /// Changes an item's entry (made when missing, dropped when left empty).
    mutating func changeEntry(_ id: UUID, _ change: (inout PanelEntry) -> Void) {
        if let i = entries.firstIndex(where: { $0.id == id }) {
            change(&entries[i])
            if entries[i].isEmpty { entries.remove(at: i) }
        } else {
            var e = PanelEntry(id: id)
            change(&e)
            if !e.isEmpty { entries.append(e) }
        }
    }

    /// Whether `bin` is `ancestor` or inside it, however deep.
    public func bin(_ bin: UUID?, isInside ancestor: UUID) -> Bool {
        var seen = Set<UUID>(), at = bin
        while let b = at, seen.insert(b).inserted {
            if b == ancestor { return true }
            at = self.bin(b)?.parent
        }
        return false
    }
}

extension Project {
    /// The Project panel's organisation. Setting an empty one takes it out of the file.
    public var panel: ProjectPanel {
        get { panelStore ?? ProjectPanel() }
        set { panelStore = newValue.isEmpty ? nil : newValue }
    }

    // MARK: Looking up

    /// Whether an id is a media item or a subclip of this project.
    public func isPanelItem(_ id: UUID) -> Bool { mediaItem(id) != nil || panel.subclip(id) != nil }

    /// The bin an item, bin or smart bin is in (nil: the top).
    public func binOf(_ id: UUID) -> UUID? {
        let panel = self.panel
        if let b = panel.bin(id) { return b.parent }
        if let s = panel.smartBin(id) { return s.parent }
        guard let bin = panel.entry(id)?.bin, panel.bin(bin) != nil else { return nil }
        return bin
    }

    /// The bins from the top down to `bin` (itself included), for a path bar. Empty for the top.
    public func binPath(_ bin: UUID?) -> [Bin] {
        var out: [Bin] = [], seen = Set<UUID>(), at = bin
        while let id = at, seen.insert(id).inserted, let b = panel.bin(id) {
            out.insert(b, at: 0)
            at = b.parent
        }
        return out
    }

    /// The part of the media a panel item stands for, in the media item's time: a subclip's range (inside its
    /// media), all of a video, sound or sequence item. nil for pictures, titles and adjustment layers.
    public func sourceRange(ofItem id: UUID) -> TimeRange? {
        if let sub = panel.subclip(id) {
            guard let item = mediaItem(sub.mediaID) else { return nil }
            let start = min(max(.zero, sub.range.start), item.duration), end = min(sub.range.end, item.duration)
            return end > start ? TimeRange(start: start, end: end) : nil
        }
        guard let item = mediaItem(id), item.kind == .video || item.kind == .audio || item.kind == .sequence,
              item.duration > .zero else { return nil }
        return TimeRange(start: .zero, duration: item.duration)
    }

    // MARK: Bins

    private func checkBin(_ id: UUID?) throws {
        if let id, panel.bin(id) == nil { throw BinError.noSuchBin }
    }

    private static func cleanName(_ name: String, or fallback: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    /// A name not used by another bin in the same place: "Bin", "Bin 2", "Bin 3"…
    func freeBinName(_ base: String, in parent: UUID?) -> String {
        let taken = Set(panel.bins.filter { $0.parent == parent }.map { $0.name.lowercased() })
        guard taken.contains(base.lowercased()) else { return base }
        var n = 2
        while taken.contains("\(base) \(n)".lowercased()) { n += 1 }
        return "\(base) \(n)"
    }

    /// Makes a bin in `parent` (nil: at the top). An empty name gives "Bin" (or "Bin 2"… beside one). Gives its id.
    @discardableResult
    public mutating func addBin(name: String = "", in parent: UUID? = nil) throws -> UUID {
        try checkBin(parent)
        let bin = Bin(name: freeBinName(Project.cleanName(name, or: "Bin"), in: parent), parent: parent)
        panel.bins.append(bin)
        return bin.id
    }

    /// Moves a bin (with all it holds) into another, or to the top (nil).
    public mutating func moveBin(_ id: UUID, into parent: UUID?) throws {
        guard let i = panel.bins.firstIndex(where: { $0.id == id }) else { throw BinError.noSuchBin }
        try checkBin(parent)
        if let parent, panel.bin(parent, isInside: id) { throw BinError.wouldContainItself }
        panel.bins[i].parent = parent
    }

    /// Takes a bin away; what it held (items, bins, smart bins) goes to the bin it was in.
    public mutating func removeBin(_ id: UUID) throws {
        guard let bin = panel.bin(id) else { throw BinError.noSuchBin }
        var p = panel
        p.bins.removeAll { $0.id == id }
        for i in p.bins.indices where p.bins[i].parent == id { p.bins[i].parent = bin.parent }
        for i in p.smartBins.indices where p.smartBins[i].parent == id { p.smartBins[i].parent = bin.parent }
        for e in p.entries where e.bin == id { p.changeEntry(e.id) { $0.bin = bin.parent } }
        // A smart bin looking in it looks where its things went.
        for i in p.smartBins.indices {
            switch p.smartBins[i].filter.scope {
            case .inside(let b) where b == id: p.smartBins[i].filter.scope = .inside(bin.parent)
            case .under(let b) where b == id: p.smartBins[i].filter.scope = bin.parent.map { .under($0) } ?? .everywhere
            default: break
            }
        }
        panel = p
    }

    // MARK: Items

    /// Puts items (media items and subclips), bins and smart bins in a bin (nil: at the top). Bins that would end
    /// up inside themselves refuse the whole move (`wouldContainItself`); unknown ids refuse it too.
    public mutating func moveToBin(_ ids: [UUID], _ bin: UUID?) throws {
        try checkBin(bin)
        var p = panel
        for id in ids {
            if let i = p.bins.firstIndex(where: { $0.id == id }) {
                if let bin, p.bin(bin, isInside: id) { throw BinError.wouldContainItself }
                p.bins[i].parent = bin
            } else if let i = p.smartBins.firstIndex(where: { $0.id == id }) {
                p.smartBins[i].parent = bin
            } else if isPanelItem(id) {
                p.changeEntry(id) { $0.bin = bin }
            } else {
                throw BinError.noSuchItem
            }
        }
        panel = p
    }

    /// Renames an item (media item, subclip; a nested sequence's own name too), a bin or a smart bin. An empty
    /// name changes nothing.
    public mutating func renamePanelItem(_ id: UUID, to name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let i = panel.bins.firstIndex(where: { $0.id == id }) {
            if !name.isEmpty { panel.bins[i].name = name }
        } else if let i = panel.smartBins.firstIndex(where: { $0.id == id }) {
            if !name.isEmpty { panel.smartBins[i].name = name }
        } else if let i = panel.subclips.firstIndex(where: { $0.id == id }) {
            if !name.isEmpty { panel.subclips[i].name = name }
        } else if let m = media.firstIndex(where: { $0.id == id }) {
            guard !name.isEmpty else { return }
            media[m].name = name
            if let n = nested.firstIndex(where: { $0.id == id }) { nested[n].name = name }
        } else {
            throw BinError.noSuchItem
        }
    }

    private mutating func changeEntries(_ ids: [UUID], _ change: (inout PanelEntry) -> Void) throws {
        var p = panel
        for id in ids {
            guard isPanelItem(id) else { throw BinError.noSuchItem }
            p.changeEntry(id, change)
        }
        panel = p
    }

    /// Sets (nil: clears) the colour label of items and bins.
    public mutating func setLabel(_ label: MediaLabel?, of ids: [UUID]) throws {
        let before = panelStore
        var p = panel
        var items: [UUID] = []
        for id in ids {
            if let i = p.bins.firstIndex(where: { $0.id == id }) { p.bins[i].label = label } else { items.append(id) }
        }
        panel = p
        do { try changeEntries(items) { $0.label = label } } catch { panelStore = before; throw error }
    }

    /// Sets the star rating of items, kept within 0…5.
    public mutating func setRating(_ stars: Int, of ids: [UUID]) throws {
        let stars = min(max(stars, 0), 5)
        try changeEntries(ids) { $0.rating = stars }
    }

    /// Marks items as favourites, rejects, or neither.
    public mutating func setFlag(_ flag: MediaFlag, of ids: [UUID]) throws {
        try changeEntries(ids) { $0.flag = flag }
    }

    /// An item's notes (free text; empty: none).
    public mutating func setNotes(_ notes: String, of id: UUID) throws {
        try changeEntries([id]) { $0.notes = notes }
    }

    /// What was read from an item's file. Not an edit of its own: the engine sets it without an undo step.
    public mutating func setDetails(_ details: MediaDetails?, of id: UUID) {
        guard isPanelItem(id) else { return }
        panel.changeEntry(id) { $0.details = details }
    }

    // MARK: Subclips

    /// A part of a media item as `makeSubclip` keeps it: on the project's frames, inside the media, at least a frame.
    private func subclipRange(of mediaID: UUID, _ range: TimeRange?) throws -> TimeRange {
        guard let item = mediaItem(mediaID) else { throw EditError.noSuchMedia }
        guard item.kind == .video || item.kind == .audio || item.kind == .sequence else { throw EditError.wrongTrackKind }
        let rate = settings.frameRate
        let wanted = range ?? sourceRange(of: mediaID) ?? TimeRange(start: .zero, duration: item.duration)
        let start = max(.zero, rate.snap(wanted.start))
        let end = min(rate.snap(wanted.end), item.duration)
        guard end - start >= frame else { throw EditError.outOfRange }
        return TimeRange(start: start, end: end)
    }

    /// Makes a subclip of a video, sound or sequence item (or of a subclip: a part of its media inside it).
    /// `range` is in the media's time (nil: the media's source marks, else all of it), kept on the project's frames
    /// and inside the media (a subclip's: inside the subclip). An empty name gives "<media> subclip" ("… 2"…). It
    /// goes in `bin` (nil: the bin `id` is in). `addedAt` is its date added (the engine gives the clock's).
    /// Gives its id.
    @discardableResult
    public mutating func makeSubclip(of id: UUID, range: TimeRange? = nil, name: String = "",
                                     in bin: UUID? = nil, addedAt: Date? = nil) throws -> UUID {
        try transact { p in
            try p.makeSubclipNow(of: id, range: range, name: name, in: bin.map { UUID?.some($0) }, addedAt: addedAt)
        }
    }

    private mutating func makeSubclipNow(of id: UUID, range: TimeRange?, name: String, in bin: UUID??,
                                         addedAt: Date?) throws -> UUID {
        var mediaID = id
        var wanted = range
        if let parent = panel.subclip(id) {
            mediaID = parent.mediaID
            let outer = parent.range
            let r = range ?? outer
            let start = max(r.start, outer.start), end = min(r.end, outer.end)
            guard end > start else { throw EditError.outOfRange }
            wanted = TimeRange(start: start, end: end)
        } else if mediaItem(id) == nil {
            throw BinError.noSuchItem
        }
        let r = try subclipRange(of: mediaID, wanted)
        let item = mediaItem(mediaID)!
        let target: UUID? = bin ?? binOf(id)
        try checkBin(target)
        var base = Project.cleanName(name, or: item.name + " subclip")
        if name.trimmingCharacters(in: .whitespaces).isEmpty {
            let taken = Set(panel.subclips.map(\.name))
            if taken.contains(base) {
                var n = 2
                while taken.contains("\(base) \(n)") { n += 1 }
                base = "\(base) \(n)"
            }
        }
        let sub = Subclip(mediaID: mediaID, name: base, range: r)
        panel.subclips.append(sub)
        panel.changeEntry(sub.id) { e in
            e.bin = target
            if let addedAt { e.details = MediaDetails(added: addedAt) }
        }
        return sub.id
    }

    /// Makes many subclips of one media item in one go (for scene detection or a shot list): one per range (in the
    /// media's time; ranges shorter than a frame once on the frames are skipped), named by `names` where given,
    /// else "<media> shot 1", "… shot 2"…. With `inNewBin` they go in a new bin of that name, made in the bin the
    /// media is in; else in the media's bin. Gives the bin made (if any) and the subclips' ids, in order.
    @discardableResult
    public mutating func makeSubclips(of mediaID: UUID, ranges: [TimeRange], names: [String] = [],
                                      inNewBin binName: String? = nil,
                                      addedAt: Date? = nil) throws -> (bin: UUID?, subclips: [UUID]) {
        guard let item = mediaItem(mediaID) else { throw EditError.noSuchMedia }
        return try transact { p in
            var bin = p.binOf(mediaID)
            var made: UUID?
            if let binName {
                made = try p.addBin(name: binName, in: bin)
                bin = made
            }
            var ids: [UUID] = []
            for (i, r) in ranges.enumerated() {
                let name = i < names.count && !names[i].isEmpty ? names[i] : "\(item.name) shot \(i + 1)"
                do {
                    ids.append(try p.makeSubclipNow(of: mediaID, range: r, name: name, in: .some(bin), addedAt: addedAt))
                } catch EditError.outOfRange {
                    continue
                }
            }
            return (made, ids)
        }
    }

    /// Changes a subclip's in and out (in its media's time, on frames, inside the media). Clips already placed
    /// from it stay as they are.
    public mutating func setSubclipRange(_ id: UUID, _ range: TimeRange) throws {
        guard let i = panel.subclips.firstIndex(where: { $0.id == id }) else { throw BinError.noSuchItem }
        let r = try subclipRange(of: panel.subclips[i].mediaID, range)
        panel.subclips[i].range = r
    }

    // MARK: Removing

    /// Takes items, bins and smart bins out of the panel: subclips go (their clips stay), bins go with their
    /// contents moving up (`removeBin`), and media items go only when no timeline uses them (`BinError.inUse`
    /// otherwise; a nested sequence also only when nothing else holds it and it isn't open), with their subclips
    /// and source marks. Gives the media items taken out: their files are the engine's to remove.
    @discardableResult
    public mutating func removePanelItems(_ ids: [UUID]) throws -> [MediaItem] {
        try transact { p in
            let used = p.mediaUsedAnywhere
            var gone: [MediaItem] = []
            for id in ids {
                if p.panel.bin(id) != nil {
                    try p.removeBin(id)
                } else if p.panel.smartBin(id) != nil {
                    p.panel.smartBins.removeAll { $0.id == id }
                } else if p.panel.subclip(id) != nil {
                    p.panel.subclips.removeAll { $0.id == id }
                    p.panel.entries.removeAll { $0.id == id }
                } else if let item = p.mediaItem(id) {
                    guard !used.contains(id) else { throw BinError.inUse }
                    if item.kind == .sequence {
                        guard p.focusedSequence != id else { throw BinError.sequenceOpen }
                        p.nested.removeAll { $0.id == id }
                    }
                    p.media.removeAll { $0.id == id }
                    p.sourceMarks.removeAll { $0.mediaID == id }
                    gone.append(item)
                } else {
                    throw BinError.noSuchItem
                }
            }
            p.prunePanel()
            return gone
        }
    }

    /// Drops what the panel keeps for media that is gone: their subclips, and entries of items that are no more.
    /// Entries in bins that are gone go to the top; smart bins in such a bin too.
    public mutating func prunePanel() {
        guard panelStore != nil else { return }
        var p = panel
        let mediaIDs = Set(media.map(\.id))
        p.subclips.removeAll { !mediaIDs.contains($0.mediaID) }
        let items = mediaIDs.union(p.subclips.map(\.id))
        let bins = Set(p.bins.map(\.id))
        p.entries.removeAll { !items.contains($0.id) }
        for e in p.entries where e.bin.map({ !bins.contains($0) }) ?? false { p.changeEntry(e.id) { $0.bin = nil } }
        for i in p.bins.indices where p.bins[i].parent.map({ !bins.contains($0) }) ?? false { p.bins[i].parent = nil }
        for i in p.smartBins.indices where p.smartBins[i].parent.map({ !bins.contains($0) }) ?? false {
            p.smartBins[i].parent = nil
        }
        panel = p
    }

    // MARK: Smart bins

    /// Saves a search as a smart bin in `parent` (nil: at the top). Gives its id.
    @discardableResult
    public mutating func addSmartBin(name: String = "", filter: MediaFilter, sort: MediaSort = MediaSort(),
                                     in parent: UUID? = nil) throws -> UUID {
        try checkBin(parent)
        let bin = SmartBin(name: Project.cleanName(name, or: "Smart bin"), parent: parent, filter: filter, sort: sort)
        panel.smartBins.append(bin)
        return bin.id
    }

    /// Changes a smart bin's search and order.
    public mutating func updateSmartBin(_ id: UUID, filter: MediaFilter, sort: MediaSort? = nil) throws {
        guard let i = panel.smartBins.firstIndex(where: { $0.id == id }) else { throw BinError.noSuchBin }
        panel.smartBins[i].filter = filter
        if let sort { panel.smartBins[i].sort = sort }
    }

    // MARK: Placing

    /// Puts a panel item on a track: a media item as `insert(media:)` does, a subclip as a clip of its media with
    /// the subclip's range (with its sound linked on an audio track, as for the whole file). Gives the clip put on
    /// `trackID`.
    @discardableResult
    public mutating func insert(item id: UUID, inTrack trackID: UUID, at start: Time, mode: PlaceMode = .nearestFree,
                                linkSound: Bool = true, streams: AudioStreamLayout? = nil) throws -> Clip {
        guard let sub = panel.subclip(id) else {
            guard mediaItem(id) != nil else { throw BinError.noSuchItem }
            return try insert(media: id, inTrack: trackID, at: start, mode: mode, linkSound: linkSound, streams: streams)
        }
        guard let range = sourceRange(ofItem: id) else { throw EditError.outOfRange }
        let duration = Time(flicks: frames(in: range.duration, speed: 1) * frame.flicks)
        guard duration >= frame else { throw EditError.outOfRange }
        return try transact { p in
            // Placed as the whole file is, then cut to the subclip's part before anything else moves: the same
            // track choice, sound link and checks as `insert(media:)`, on a copy of the media item as long as
            // the subclip, starting at its in.
            guard let m = p.media.firstIndex(where: { $0.id == sub.mediaID }) else { throw EditError.noSuchMedia }
            let real = p.media[m]
            p.media[m].duration = duration
            let placed = try p.insert(media: sub.mediaID, inTrack: trackID, at: start, mode: mode, linkSound: linkSound,
                                      streams: streams)
            p.media[m] = real
            let group = p.linkedClips(of: placed.id).map(\.id) + [placed.id]
            for t in p.tracks.indices {
                for c in p.tracks[t].clips.indices where group.contains(p.tracks[t].clips[c].id) {
                    p.tracks[t].clips[c].sourceStart = range.start
                }
            }
            return p.clip(placed.id) ?? placed
        }
    }

    /// A three-point edit (`sourceEdit(media:)`) of a panel item: a subclip gives the part of its media it covers
    /// (narrowed by `marks`, in the media's time, when given); a media item uses explicit marks when given, otherwise its saved marks.
    @discardableResult
    public mutating func sourceEdit(item id: UUID, marks: TimeRange? = nil, mode: SourceEditMode, at playhead: Time,
                                    videoTrack: UUID?, audioTrack: UUID?, fitToFill: Bool = false) throws -> [Clip] {
        let sub = panel.subclip(id)
        let mediaID = sub?.mediaID ?? id
        guard mediaItem(mediaID) != nil else { throw BinError.noSuchItem }
        if sub == nil && marks == nil {
            return try sourceEdit(media: id, mode: mode, at: playhead, videoTrack: videoTrack, audioTrack: audioTrack,
                                  fitToFill: fitToFill)
        }
        guard var range = sourceRange(ofItem: id) else { throw EditError.outOfRange }
        if let marks {
            let start = max(range.start, marks.start), end = min(range.end, marks.end)
            guard end > start else { throw EditError.outOfRange }
            range = TimeRange(start: start, end: end)
        }
        return try transact { p in
            // Temporarily use the requested range without replacing saved marks.
            let kept = p.sourceMarks
            p.sourceMarks.removeAll { $0.mediaID == mediaID }
            p.sourceMarks.append(SourceMarks(mediaID: mediaID, inPoint: range.start, outPoint: range.end))
            let placed = try p.sourceEdit(media: mediaID, mode: mode, at: playhead, videoTrack: videoTrack,
                                          audioTrack: audioTrack, fitToFill: fitToFill)
            p.sourceMarks = kept
            return placed
        }
    }

    // MARK: Checking

    func panelProblems() -> [String] {
        guard let p = panelStore else { return [] }
        var out: [String] = []
        if p.isEmpty { out.append("empty panel saved") }
        let binIDs = p.bins.map(\.id)
        if Set(binIDs).count != binIDs.count { out.append("bin id used twice") }
        for bin in p.bins {
            if let parent = bin.parent, p.bin(parent) == nil { out.append("bin \(bin.name) in a bin that is gone") }
            if let parent = bin.parent, p.bin(parent, isInside: bin.id) { out.append("bin \(bin.name) inside itself") }
        }
        for s in p.smartBins where s.parent.map({ p.bin($0) == nil }) ?? false { out.append("smart bin in a bin that is gone") }
        let subIDs = p.subclips.map(\.id)
        if Set(subIDs).count != subIDs.count { out.append("subclip id used twice") }
        for sub in p.subclips {
            if mediaItem(sub.mediaID) == nil { out.append("subclip \(sub.name) without its media") }
            if sub.range.start < .zero || sub.range.duration <= .zero { out.append("subclip \(sub.name) with no length") }
            if mediaItem(sub.id) != nil { out.append("subclip id is a media item's") }
        }
        let entryIDs = p.entries.map(\.id)
        if Set(entryIDs).count != entryIDs.count { out.append("panel entry used twice") }
        for e in p.entries {
            if e.isEmpty { out.append("empty panel entry kept") }
            if !isPanelItem(e.id) { out.append("panel entry of an item that is gone") }
            if let bin = e.bin, p.bin(bin) == nil { out.append("item in a bin that is gone") }
            if !(0...5).contains(e.rating) { out.append("rating outside 0…5") }
        }
        return out
    }
}

/// Readable names of the codecs in media files, from their four-character codes (QuickTime / MP4 sample
/// descriptions).
public enum MediaCodecName {
    /// "H.264" for "avc1", and so on; the code itself (trimmed) when it isn't one of the usual ones.
    public static func name(fourCC: String) -> String {
        switch fourCC {
        case "avc1", "avc3": return "H.264"
        case "hvc1", "hev1": return "HEVC"
        case "dvh1", "dvhe": return "HEVC (Dolby Vision)"
        case "apco": return "ProRes 422 Proxy"
        case "apcs": return "ProRes 422 LT"
        case "apcn": return "ProRes 422"
        case "apch": return "ProRes 422 HQ"
        case "ap4h": return "ProRes 4444"
        case "ap4x": return "ProRes 4444 XQ"
        case "aprn": return "ProRes RAW"
        case "aprh": return "ProRes RAW HQ"
        case "jpeg", "mjpa", "mjpb": return "Motion JPEG"
        case "mp4v": return "MPEG-4"
        case "vp08": return "VP8"
        case "vp09": return "VP9"
        case "av01": return "AV1"
        case "aac ", "mp4a": return "AAC"
        case "lpcm", "sowt", "twos", "in24", "in32", "fl32", "fl64", "raw ": return "PCM"
        case ".mp3", "mp3 ": return "MP3"
        case "alac": return "Apple Lossless"
        case "ac-3": return "AC-3"
        case "ec-3": return "E-AC-3"
        case "opus", "Opus": return "Opus"
        case "fLaC", "flac": return "FLAC"
        default: return fourCC.trimmingCharacters(in: .whitespaces)
        }
    }

    /// The same for a code as a number (CoreMedia's `FourCharCode`, big-endian characters).
    public static func name(code: UInt32) -> String {
        let bytes = [UInt8(code >> 24 & 0xFF), UInt8(code >> 16 & 0xFF), UInt8(code >> 8 & 0xFF), UInt8(code & 0xFF)]
        // Linear PCM is code 'lpcm'; CoreAudio's own formats come as the same kind of code.
        return name(fourCC: String(decoding: bytes, as: UTF8.self))
    }
}
