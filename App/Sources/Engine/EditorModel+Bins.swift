import EditorCore
import Foundation

// The Project panel: bins, labels, ratings, notes, subclips, smart bins, search and where-used (EditorCore:
// Bins.swift, BinSearch.swift). Reads look at the whole project (every timeline), whichever sequence is open.
// Every change is one undo step; panel changes are made on the whole project (`editProject`), placing on the
// timeline being edited (`edit`).
extension EditorModel {
    // MARK: Reading

    /// The panel's bins, smart bins, subclips and entries as they are now.
    var panel: ProjectPanel { rootProject.panel }

    /// One bin's list (nil: the top): its bins and smart bins by name, then its items sorted.
    func binContents(_ bin: UUID?, sortedBy sort: MediaSort = MediaSort()) -> BinContents {
        rootProject.binContents(bin, sortedBy: sort)
    }

    /// The items that match a search (the search field, the filter menu), sorted.
    func searchMedia(_ filter: MediaFilter, sortedBy sort: MediaSort = MediaSort()) -> [PanelItem] {
        rootProject.panelItems(matching: filter, sortedBy: sort)
    }

    /// What a smart bin shows now.
    func smartBinItems(_ id: UUID) -> [PanelItem] { rootProject.smartBinItems(id) }

    /// One item (media item or subclip) as the panel shows it.
    func panelItem(_ id: UUID) -> PanelItem? { rootProject.panelItem(id) }

    /// The bins from the top down to this one, for a path bar.
    func binPath(_ bin: UUID?) -> [Bin] { rootProject.binPath(bin) }

    /// Every clip that uses an item, on every timeline (a subclip: its media's clips inside its range).
    func whereUsed(_ id: UUID) -> [MediaPlacement] { rootProject.whereUsed(id) }

    /// How often the timelines use an item; a picture and its linked sound count once.
    func usageCount(_ id: UUID) -> Int { rootProject.usageCount(id) }

    /// The name of the timeline a use is on ("Main", or the sequence's name).
    func timelineName(of use: MediaPlacement) -> String {
        use.sequenceID.flatMap { rootProject.nestedSequence($0)?.name } ?? "Main"
    }

    /// Shows a use: opens its timeline (the main one, or the nested sequence it is in, from the main one), puts the
    /// playhead at the clip's start and selects it. False if the clip is gone or a drag is going on.
    @discardableResult
    func reveal(_ use: MediaPlacement) -> Bool {
        guard !isDragging else { return false }
        if let seq = use.sequenceID {
            if timelinePath.last != seq {
                while !timelinePath.isEmpty { closeSequence() }
                guard openSequence(seq) else { return false }
            }
        } else {
            while !timelinePath.isEmpty { closeSequence() }
        }
        guard let clip = project.clip(use.clipID) else { return false }
        selection = clip.id
        player.seek(to: clip.start)
        return true
    }

    // MARK: Bins

    /// A new bin in `parent` (nil: at the top); an empty name gives "Bin", "Bin 2"… Gives its id.
    @discardableResult
    func addBin(name: String = "", in parent: UUID? = nil) -> UUID? {
        var made: UUID?
        panelEdit("New bin") { made = try $0.addBin(name: name, in: parent) }
        return made
    }

    /// Renames a bin, smart bin, subclip or media item (a sequence's timeline too).
    @discardableResult
    func renamePanelItem(_ id: UUID, to name: String) -> Bool {
        panelEdit("Rename") { try $0.renamePanelItem(id, to: name) }
    }

    /// Moves items, bins and smart bins into a bin (nil: to the top), as a drag onto a bin does.
    @discardableResult
    func moveToBin(_ ids: [UUID], _ bin: UUID?) -> Bool {
        panelEdit("Move to bin") { try $0.moveToBin(ids, bin) }
    }

    /// Takes a bin away; what was in it goes to the bin it was in.
    @discardableResult
    func removeBin(_ id: UUID) -> Bool {
        panelEdit("Delete bin") { try $0.removeBin(id) }
    }

    // MARK: Labels, ratings, notes

    @discardableResult
    func setLabel(_ label: MediaLabel?, of ids: [UUID]) -> Bool {
        panelEdit(label == nil ? "Clear label" : "Label") { try $0.setLabel(label, of: ids) }
    }

    /// 0…5 stars.
    @discardableResult
    func setRating(_ stars: Int, of ids: [UUID]) -> Bool {
        panelEdit("Rating") { try $0.setRating(stars, of: ids) }
    }

    @discardableResult
    func setFlag(_ flag: MediaFlag, of ids: [UUID]) -> Bool {
        panelEdit(flag == .reject ? "Reject" : flag == .favorite ? "Favourite" : "Clear flag") { try $0.setFlag(flag, of: ids) }
    }

    /// An item's notes. While typing, wrap it in `beginDrag()` / `endDrag("Notes")` so it is one undo step.
    @discardableResult
    func setNotes(_ notes: String, of id: UUID) -> Bool {
        panelEdit("Notes") { try $0.setNotes(notes, of: id) }
    }

    // MARK: Subclips

    /// Makes a subclip of a video, sound or sequence item, or of a subclip. `range` in the media's time; nil: the
    /// item's source marks (all of it when unmarked; a subclip's own range). Goes in `bin`, else beside its media.
    /// Gives its id.
    @discardableResult
    func makeSubclip(of id: UUID, range: TimeRange? = nil, name: String = "", in bin: UUID? = nil) -> UUID? {
        var made: UUID?
        let now = Date()
        panelEdit("Make subclip") { made = try $0.makeSubclip(of: id, range: range, name: name, in: bin, addedAt: now) }
        return made
    }

    /// Many subclips of one media item in one step (scene detection, a shot list), optionally in a new bin.
    @discardableResult
    func makeSubclips(of mediaID: UUID, ranges: [TimeRange], names: [String] = [], inNewBin binName: String? = nil)
        -> (bin: UUID?, subclips: [UUID])? {
        var made: (bin: UUID?, subclips: [UUID])?
        let now = Date()
        panelEdit("Make subclips") {
            made = try $0.makeSubclips(of: mediaID, ranges: ranges, names: names, inNewBin: binName, addedAt: now)
        }
        return made
    }

    /// Changes a subclip's in and out. Clips placed from it stay as they are.
    @discardableResult
    func setSubclipRange(_ id: UUID, _ range: TimeRange) -> Bool {
        panelEdit("Subclip in and out") { try $0.setSubclipRange(id, range) }
    }

    // MARK: Smart bins

    @discardableResult
    func addSmartBin(name: String = "", filter: MediaFilter, sort: MediaSort = MediaSort(), in parent: UUID? = nil) -> UUID? {
        var made: UUID?
        panelEdit("New smart bin") { made = try $0.addSmartBin(name: name, filter: filter, sort: sort, in: parent) }
        return made
    }

    @discardableResult
    func updateSmartBin(_ id: UUID, filter: MediaFilter, sort: MediaSort? = nil) -> Bool {
        panelEdit("Change smart bin") { try $0.updateSmartBin(id, filter: filter, sort: sort) }
    }

    // MARK: Removing

    /// Deletes from the project: subclips, smart bins, bins (their contents move up) and media items no timeline
    /// uses (with their subclips). Media in use is refused with a message. One undo step; the files of media taken
    /// out are removed once the project is closed (or next opened), if still unused then.
    @discardableResult
    func removeFromProject(_ ids: [UUID]) -> Bool {
        var removed: [MediaItem] = []
        if ids.contains(where: { rootProject.mediaItem($0) != nil }) { snapshotBefore("Delete media") }
        guard panelEdit("Delete", { removed = try $0.removePanelItems(ids) }) else { return false }
        mediaManager.markForRemoval(removed.map { ($0.fileName, $0.id) })
        return true
    }

    // MARK: Placing

    /// Puts a panel item (media item or subclip) on the timeline being edited at the playhead (or `time`), on
    /// `track` when it fits (else the first unlocked track of its kind); a subclip plays its range. The clip is
    /// selected. False, with a message, when it can't go there.
    @discardableResult
    func placeItem(_ id: UUID, at time: Time? = nil, track: UUID? = nil, mode: PlaceMode = .nearestFree,
                   streams: AudioStreamLayout? = nil) -> Bool {
        let p = project
        guard let mediaID = p.panel.subclip(id)?.mediaID ?? p.mediaItem(id)?.id, let item = p.mediaItem(mediaID) else { return false }
        let kind: TrackKind = item.kind == .audio ? .audio : .video
        let tracks = p.tracks.filter { $0.kind == kind && !$0.locked }
        guard let target = tracks.first(where: { $0.id == track })?.id ?? tracks.first?.id else {
            message = kind == .audio ? "Every audio track is locked." : "Every video track is locked."
            return false
        }
        let start = time ?? player.time
        var placed: Clip?
        let done = proEdit("Add clip") { p in
            p.matchFirstVideo(item)
            placed = try p.insert(item: id, inTrack: target, at: start, mode: mode, streams: streams)
        }
        if done, let placed { selection = placed.id }
        return done
    }

    /// A three-point edit of a panel item (as `insertSource` / `overwriteSource` for a media item): a subclip gives
    /// its range, narrowed by `marks` (in the media's time) when the source viewer marked part of it.
    @discardableResult
    func sourceEditItem(_ id: UUID, marks: TimeRange? = nil, mode: SourceEditMode, videoTrack: UUID?,
                        audioTrack: UUID?, fitToFill: Bool = false) -> Bool {
        let playhead = player.time
        var placed: [Clip] = []
        let done = proEdit(fitToFill ? "Fit to fill" : mode.title) { p in
            if let mediaID = p.panel.subclip(id)?.mediaID ?? p.mediaItem(id)?.id, let item = p.mediaItem(mediaID) {
                p.matchFirstVideo(item)
            }
            placed = try p.sourceEdit(item: id, marks: marks, mode: mode, at: playhead, videoTrack: videoTrack,
                                      audioTrack: audioTrack, fitToFill: fitToFill)
        }
        if done, let first = placed.first {
            selection = first.id
            player.seek(to: first.end)
        }
        return done
    }

    // MARK: File details

    /// Reads the dates and codecs of media that doesn't have them yet (and the size, frame rate and HDR colour of
    /// videos from before those were read) and keeps them in the project, with no undo step. Runs after opening and
    /// importing. The files are read off the main thread (`MediaDetailsReader.read` isn't main-actor isolated).
    @MainActor
    func fillMediaDetails(for batch: [MediaItem]? = nil, revisions: [String: MediaFileIdentity] = [:]) async {
        let missing = (batch ?? rootProject.media).filter { item in
            item.hasFile && !item.fileName.isEmpty
                && (rootProject.panel.entry(item.id)?.details == nil || (item.kind == .video && item.color == nil))
        }
        guard !missing.isEmpty else { return }
        var found: [ScannedDetail] = []
        for item in missing {
            if isGone { return }
            if let result = await MediaDetailsReader.read(item, at: library.url(item)) {
                found.append((item.id, item.fileName, result))
            }
        }
        // The first recording can change at the same path while a later
        // recording is being read. Check the original batch off the main actor.
        if !revisions.isEmpty {
            let changed = await Task.detached(priority: Task.currentPriority) { [folder = library.folder] in
                Set(revisions.compactMap { name, revision in
                    MediaFileIdentity.readOnWorker(folder.appendingPathComponent(name)) == revision ? nil : name
                })
            }.value
            found.removeAll { changed.contains($0.fileName) }
        }
        guard !found.isEmpty, !isGone else { return }
        // Edits made while the scan ran usually share their media and bins.
        // Reuse only an exact match within this one history amendment.
        var last: (media: [MediaItem], panel: ProjectPanel, updated: [MediaItem], details: ProjectPanel)?
        let before = rootProject
        amendWithoutUndo(afterDrag: true) { project in
            if let last, project.media == last.media, project.panel == last.panel {
                project.media = last.updated
                if last.panel != last.details { project.panel = last.details }
                return
            }
            let media = project.media, panel = project.panel
            for entry in found {
                // Only where the item is still the same file (an undo can't bring back another one by this id).
                guard let m = project.media.firstIndex(where: { $0.id == entry.id && $0.fileName == entry.fileName }) else { continue }
                if project.panel.entry(entry.id)?.details == nil { project.setDetails(entry.result.details, of: entry.id) }
                if let w = entry.result.width, let h = entry.result.height, w > 0, h > 0,
                   project.media[m].width == 0 || project.media[m].height == 0 {
                    project.media[m].width = w
                    project.media[m].height = h
                }
                if project.media[m].frameRate == nil, let rate = entry.result.frameRate { project.media[m].frameRate = rate }
                if project.media[m].color == nil, let color = entry.result.color { project.media[m].color = color }
            }
            last = (media, panel, project.media, project.panel)
        }
        // File details may arrive during a local Project drag. Only let the
        // drag follow a panel-only scan, never changed media or an edit.
        if before.panel != rootProject.panel {
            var scanned = before
            scanned.panel = rootProject.panel
            if scanned == rootProject { scannedPanel.send((before, scanned)) }
        }
    }

    // MARK: Helpers

    /// `editProject`, and outside a drag a message saying why it couldn't be done.
    @discardableResult
    private func panelEdit(_ name: String, _ change: (inout Project) throws -> Void) -> Bool {
        var failure: Error?
        let done = editProject(name) { p in
            do { try change(&p) } catch { failure = error; throw error }
        }
        if !done, !isDragging, let failure { message = EditorModel.describePanel(failure) }
        return done
    }

    static func describePanel(_ error: Error) -> String {
        switch error {
        case BinError.inUse: return "It's used on a timeline. Remove its clips first."
        case BinError.wouldContainItself: return "A bin can't go inside itself."
        case BinError.sequenceOpen: return "Close the sequence first."
        case BinError.noSuchBin, BinError.noSuchItem: return "It isn't in the project any more."
        case EditError.wrongTrackKind: return "Only video, sound and sequences have subclips."
        case EditError.outOfRange: return "That part is outside the media, or shorter than a frame."
        default: return describe(error)
        }
    }
}
