import EditorCore
import Foundation
import UIKit
import UniformTypeIdentifiers

// Copying and pasting clips, several selected clips, groups and paste attributes, for the screens. The rules are
// Core's (Clipboard.swift, Groups.swift, Attributes.swift); docs/effects-and-keyframes.md, "Copy, paste and group
// clips".
//
// The clipboard: a copy goes on the system clipboard (`UIPasteboard.general`) as JSON under the app's own type
// `com.destinova.studio.clips` (declared in project.yml), only on this device (`localOnly`: not handed to other
// devices by Universal Clipboard), and is also kept in memory with the clipboard's `changeCount`. While nothing
// else was copied since, a paste uses the memory copy and reads nothing. Reading the system clipboard is needed
// only for a copy made by another window of the app (or the app before it was restarted): iOS asks "Allow Paste?"
// only for what another app put there, and checking which kinds are there (`contains(pasteboardTypes:)`) never
// asks. A paste into another project copies the media files (and imported looks and stabilisation analyses) from
// the project they were copied from; a file that is gone is added unlinked, to relink.
extension UTType {
    /// Clips copied in the editor (`ClipClipboard`).
    static let destinovaClips = UTType(exportedAs: ClipClipboard.typeIdentifier, conformingTo: .data)
}

/// The last clips copied in this run of the app, whichever project they came from (a paste into another project
/// finds them here).
final class ClipClipboardMemory: @unchecked Sendable {
    static let shared = ClipClipboardMemory()
    private let lock = NSLock()
    private var stored: (board: ClipClipboard, changeCount: Int?)?

    /// The copy, and the system clipboard's `changeCount` right after it was put there (nil: it couldn't be): while
    /// the count is the same, nothing else was copied since.
    var current: (board: ClipClipboard, changeCount: Int?)? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    /// The copy while the clipboard's count is still `changeCount`.
    func board(ifUnchanged changeCount: Int) -> ClipClipboard? {
        guard let current, current.changeCount == changeCount else { return nil }
        return current.board
    }
}

extension EditorModel {
    // MARK: Selecting several clips

    /// Every selected clip with the clips linked and grouped with them, in timeline order (by track, then time):
    /// what copy, cut, delete, duplicate, group, nest and paste attributes act on. The timeline shows them all as
    /// selected.
    var selectedIDs: [UUID] {
        var chosen = selectedClipIDs
        if let selection, !chosen.contains(selection) { chosen.insert(selection) }
        guard !chosen.isEmpty else { return [] }
        let timeline = project
        // Avoid indexing every link and group when the selection cannot expand.
        if chosen.count == 1, let id = chosen.first {
            guard let at = timeline.locate(id) else { return [] }
            let clip = timeline.tracks[at.track].clips[at.clip]
            if clip.groupID == nil {
                if clip.linkID == nil { return [id] }
                // A recording often has just one linked sound clip. Core gives the tapped
                // member first, while timeline operations expect the earlier track first.
                let linked = timeline.linkedClips(of: id)
                if linked.count == 2, linked[1].groupID == nil, let other = timeline.locate(linked[1].id) {
                    return at < other ? [id, linked[1].id] : [linked[1].id, id]
                }
            }
        } else if chosen.count == timeline.tracks.reduce(0, { $0 + $1.clips.count }) {
            let all = timeline.tracks.flatMap { $0.clips.map(\.id) }
            // Undo can exchange one clip for another without changing the count.
            if all.allSatisfy(chosen.contains) { return all }
        }
        return timeline.selectionClosure(Array(chosen))
    }

    /// The selected ids with the inspector's clip first (where Copy takes Paste Attributes' settings from).
    private var selectedIDsPrimaryFirst: [UUID] {
        let all = selectedIDs
        guard let selection, all.contains(selection) else { return all }
        return [selection] + all.filter { $0 != selection }
    }

    var hasSelection: Bool { !selectedIDs.isEmpty }

    /// Whether a clip shows as selected (chosen, or linked or grouped with a chosen one).
    func isSelected(_ clipID: UUID) -> Bool { selectedIDs.contains(clipID) }

    /// A tap on a clip: it alone (nil: nothing). `extending` (Shift or ⌘ held, or a multi-select mode): adds it to
    /// the selection, or takes it out when it is in it already.
    func select(_ clipID: UUID?, extending: Bool = false) {
        guard let clipID else {
            selection = nil
            return
        }
        guard extending else {
            selectedClipIDs = [clipID]
            selection = clipID
            return
        }
        let group = Set(project.selectionClosure([clipID]))
        if selectedClipIDs.contains(where: group.contains) || group.contains(selection ?? UUID()) {
            // Out, with what goes with it.
            selectedClipIDs.subtract(group)
            if let selection, group.contains(selection) { self.selection = selectedClipIDs.first }
        } else {
            selectedClipIDs.insert(clipID)
            selection = clipID
        }
    }

    /// Selects these clips (a marquee drawn over the timeline); the first becomes `selection`.
    func select(_ clipIDs: [UUID]) {
        let present = existingIDs(Set(clipIDs), in: project)
        selectedClipIDs = present
        selection = clipIDs.first(where: present.contains)
    }

    /// Selects every clip of the timeline being edited.
    func selectAll() {
        let all = project.tracks.flatMap { $0.clips.map(\.id) }
        selectedClipIDs = Set(all)
        selection = all.first
    }

    /// Dropping the inspector's clip clears the selection. Losing only secondary clips keeps the rest.
    func reconcileSelection() {
        let chosen = selectedClipIDs
        guard !chosen.isEmpty || selection != nil else { return }
        let timeline = project
        if let id = selection {
            guard timeline.locate(id) != nil else { selection = nil; return }
            if chosen.count == 1 && chosen.contains(id) { return }
        }
        let present = existingIDs(chosen, in: timeline)
        if present.count != chosen.count { selectedClipIDs = present }
    }

    private func existingIDs(_ ids: Set<UUID>, in timeline: Project) -> Set<UUID> {
        // A few direct lookups cost less than hashing every clip. Larger requests
        // need only one walk of the active timeline, even after a large delete.
        if ids.count <= 4 { return ids.filter { timeline.locate($0) != nil } }
        var found = Set<UUID>()
        found.reserveCapacity(ids.count)
        for track in timeline.tracks {
            for clip in track.clips where ids.contains(clip.id) {
                found.insert(clip.id)
                if found.count == ids.count { return found }
            }
        }
        return found
    }

    /// Called when `selection` changes: a clip that isn't among the chosen ones is chosen alone.
    func selectionChanged() {
        if let selection {
            if !selectedClipIDs.contains(selection) { selectedClipIDs = [selection] }
        } else if !selectedClipIDs.isEmpty {
            selectedClipIDs = []
        }
    }

    // MARK: Copy and cut

    /// Copies the selected clips (with their linked and grouped clips) to the clipboard. False when nothing is
    /// selected.
    @discardableResult
    func copySelection(to pasteboard: UIPasteboard = .general) -> Bool {
        guard let board = try? project.copy(clips: selectedIDsPrimaryFirst),
              let data = try? board.encoded() else { return false }
        putOnClipboard(board, data: data, pasteboard)
        return true
    }

    /// Copies the selected clips to the clipboard and removes them, leaving a gap: one undo step ("Cut").
    @discardableResult
    func cutSelection(to pasteboard: UIPasteboard = .general) -> Bool {
        let ids = selectedIDsPrimaryFirst
        guard let board = try? project.copy(clips: ids), (try? ClipboardMedia.validate(board)) != nil,
              let data = try? board.encoded() else {
            message = "Couldn’t copy the selection. No clips were cut."
            return false
        }
        guard edit("Cut", { try $0.remove(clips: ids) }) else {
            message = "Couldn't cut: a track is locked."
            return false
        }
        putOnClipboard(board, data: data, pasteboard)
        return true
    }

    private func putOnClipboard(_ board: ClipClipboard, data: Data, _ pasteboard: UIPasteboard) {
        let memory = ClipClipboardMemory.shared
        pasteboard.setItems([[ClipClipboard.typeIdentifier: data]], options: [.localOnly: true])
        memory.current = (board, pasteboard === UIPasteboard.general ? pasteboard.changeCount : nil)
        if ReverseSpeech.embedded(in: board) {
            message = "The clipboard contains recoverable speech from a Reverse edit. Paste only where you trust the destination."
        }
    }

    // MARK: What is on the clipboard

    /// Whether the clipboard holds copied clips. Cheap and shows no prompt: only the kinds are looked at.
    var canPasteClips: Bool { canPasteClips(from: .general) }

    func canPasteClips(from pasteboard: UIPasteboard) -> Bool {
        if pasteboard === UIPasteboard.general,
           ClipClipboardMemory.shared.board(ifUnchanged: pasteboard.changeCount) != nil { return true }
        return pasteboard.contains(pasteboardTypes: [ClipClipboard.typeIdentifier])
    }

    /// Whether ⌘V can paste anything: clips, else media from another app.
    var canPaste: Bool { canPasteClips || canPasteMedia }

    /// The copied clips on the clipboard: the memory copy while nothing else was copied since, else read from the
    /// clipboard (written by this app, so iOS doesn't ask). nil when it holds none, or ones from a newer app.
    func clipboardContents(from pasteboard: UIPasteboard = .general) -> ClipClipboard? {
        if pasteboard === UIPasteboard.general,
           let board = ClipClipboardMemory.shared.board(ifUnchanged: pasteboard.changeCount) { return board }
        guard pasteboard.contains(pasteboardTypes: [ClipClipboard.typeIdentifier]),
              let data = pasteboard.data(forPasteboardType: ClipClipboard.typeIdentifier) else { return nil }
        do {
            return try ClipClipboard.decode(data)
        } catch ClipClipboard.Failure.newerFormat {
            message = "These clips were copied in a newer version of the app: update it to paste them."
            return nil
        } catch {
            return nil
        }
    }

    // MARK: Paste

    /// ⌘V: the copied clips when the clipboard holds some (over what is at the playhead), else the media copied
    /// in another app (`pasteMedia`). For a key press or the Edit menu's Paste. True when something was pasted.
    @MainActor
    @discardableResult
    func paste(from pasteboard: UIPasteboard = .general) async -> Bool {
        if canPasteClips(from: pasteboard) {
            guard let board = clipboardContents(from: pasteboard) else { return false }
            return await pasteClips(board)
        }
        return !(await pasteMedia(from: pasteboard)).isEmpty
    }

    /// Pastes the copied clips at the playhead (`time` when given): over what is there, or with `insert` pushing
    /// what comes later along (⇧⌘V). The copied tracks go on the same track numbers they came from unless
    /// `videoTrack` (for the lowest copied video track) or `audioTrack` (the top copied sound track) say otherwise;
    /// missing tracks are added. One undo step; the pasted clips are selected and the playhead goes to their end
    /// (as in Premiere, so pasting again lays them one after another). From another project, the media files come
    /// along first. False, with `message`, when it couldn't be done.
    @MainActor
    @discardableResult
    func pasteClips(_ board: ClipClipboard? = nil, insert: Bool = false, at time: Time? = nil,
                    videoTrack: UUID? = nil, audioTrack: UUID? = nil) async -> Bool {
        guard var board = board ?? clipboardContents() else {
            message = "There are no copied clips to paste."
            return false
        }
        guard !Task.isCancelled, !isDragging, ownsSavedSource() else { return false }
        do { try ClipboardMedia.validate(board) }
        catch { message = "The copied clips have invalid media references."; return false }
        let playhead = player.time
        let at = time ?? playhead
        var transfer: PendingPaste?
        let destination = rootProject, path = timelinePath
        let importing = board.sourceProject != destination.id
        if importing {
            guard imports == 0 else {
                message = "Wait for the current import to finish before pasting clips."
                return false
            }
            player.pause()
            imports += 1
        }
        defer { if importing { imports -= 1 } }
        if importing {
            do {
                let result = try await bringFiles(of: board, into: destination)
                guard !Task.isCancelled, !isDragging, !player.isPlaying, player.time == playhead, timelinePath == path,
                      rootProject == destination, ownsSavedSource() else {
                    result.media.discard()
                    if !Task.isCancelled { message = "The timeline changed during paste. Try again." }
                    return false
                }
                guard result.media.destinationUnchanged else {
                    result.media.discard()
                    message = "The media changed during paste. Check the files and try again."
                    return false
                }
                transfer = result
                board = result.media.board
            } catch {
                if !Task.isCancelled { message = "Couldn’t copy the pasted media. " + error.localizedDescription }
                return false
            }
        }
        var pasted: [UUID] = []
        var failure: Error?
        let done = edit(insert ? "Paste insert" : "Paste") { p in
            do {
                pasted = try p.paste(board, at: at, videoTrack: videoTrack, audioTrack: audioTrack,
                                     mode: insert ? .ripple : .overwrite)
                if let transfer {
                    try transcripts.followRelinkHistory(from: destination, to: p)
                    // No suspension or throwing work between publication and the
                    // history change. A rejected paste must never cache deleted files.
                    for (id, entry) in transfer.playback { library.install(entry, for: id) }
                    library.recordPhotos(transfer.photos)
                }
            } catch { failure = error; throw error }
        }
        guard done else {
            transfer?.media.discard()
            message = EditorModel.clipboardMessage(failure)
            return false
        }
        if let count = transfer?.media.missing, count > 0 {
            message = count == 1 ? "One file of the pasted clips couldn't be found: relink it."
                : "\(count) files of the pasted clips couldn't be found: relink them."
        }
        if ReverseSpeech.embedded(in: board) {
            message = [message, ReverseSpeech.notice].compactMap { $0 }.joined(separator: " ")
        }
        select(pasted)
        if let end = pasted.compactMap({ project.clip($0)?.end }).max() { player.seek(to: end) }
        return true
    }

    private struct PendingPaste {
        let media: ClipboardMedia
        var playback: [(UUID, MediaLibrary.Loaded?)] = []
        var photos: [(String, MediaFileIdentity?)] = []
    }

    /// For a paste into another project: copies the files the clips need from the project they were copied from
    /// into this one (media, imported looks, stabilisation analyses), off the main thread, and opens the media. A
    /// media file that can't be found comes in unlinked, to relink.
    @MainActor
    private func bringFiles(of board: ClipClipboard, into destination: Project) async throws -> PendingPaste {
        let sourceFolder = store.folder(board.sourceProject)
        let sourceMedia = store.mediaFolder(board.sourceProject)
        let targetFolder = store.folder(rootProject.id)
        let targetMedia = library.folder
        var clips = board.clips + board.nested.flatMap { $0.tracks.flatMap(\.clips) }
        clips = clips.filter { $0.color.lut?.importedID != nil || $0.stabilization != nil }
        let looks = Set(clips.compactMap { $0.color.lut?.importedID })
        let analyses = Set(clips.compactMap { $0.stabilization?.analysisID })
        let worker = Task.detached(priority: .userInitiated) {
            let files = FileManager.default
            let result = try ClipboardMedia.prepare(board, from: sourceMedia, to: targetMedia, destination: destination)
            for id in looks {
                LUTLibrary.shared.copyLook(id, from: LUTLibrary.folder(inProject: sourceFolder),
                                           to: LUTLibrary.folder(inProject: targetFolder))
            }
            let analysisFrom = sourceFolder.appendingPathComponent(StabilizationLibrary.folderName, isDirectory: true)
            let analysisTo = targetFolder.appendingPathComponent(StabilizationLibrary.folderName, isDirectory: true)
            for id in analyses {
                let to = StabilizationLibrary.file(id, in: analysisTo)
                guard !files.fileExists(atPath: to.path) else { continue }
                try? files.createDirectory(at: analysisTo, withIntermediateDirectories: true)
                try? files.copyItem(at: StabilizationLibrary.file(id, in: analysisFrom), to: to)
            }
            return result
        }
        let result = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        if !analyses.isEmpty { StabilizationLibrary.shared.register(folder: targetFolder.appendingPathComponent(StabilizationLibrary.folderName, isDirectory: true)) }
        var pending = PendingPaste(media: result)
        for item in result.added {
            if Task.isCancelled { break }
            if item.kind == .image {
                pending.photos.append((item.fileName, await MediaFileIdentity.read(library.url(item))))
            } else if item.kind == .video || item.kind == .audio {
                let entry = await library.prepare(item)
                pending.playback.append((item.id, entry.canPlay(item) ? entry : nil))
            }
        }
        return pending
    }

    static func clipboardMessage(_ error: Error?) -> String {
        switch error {
        case let error as EditError:
            switch error {
            case .trackLocked: return "Couldn't paste: a track it goes on is locked."
            case .wrongTrackKind: return "Couldn't paste: that track is of the wrong kind."
            case .nothingToPaste: return "There are no copied clips to paste."
            case .notGroupable: return "Choose at least two clips to group."
            default: return describe(error)
            }
        case let error as NestError where error == .wouldContainItself:
            return "A sequence can't go inside itself."
        default:
            return "Couldn't paste the clips here."
        }
    }

    // MARK: Paste and remove attributes

    /// What Paste Attributes can give from the clipboard (for ticking a dialog's boxes); empty without clips.
    var clipboardAttributes: ClipAttributes { clipboardContents()?.attributesSet ?? [] }

    /// Puts the chosen settings of the copied clip (the clip copied first) on the selected clips (with their
    /// linked and grouped clips), each taking what it can: one undo step ("Paste attributes").
    @discardableResult
    func pasteAttributes(_ attributes: ClipAttributes) -> Bool {
        let ids = selectedIDs
        guard !ids.isEmpty, !attributes.isEmpty, let board = clipboardContents() else { return false }
        var failure: Error?
        let done = edit("Paste attributes") { p in
            do { try p.pasteAttributes(attributes, from: board, to: ids) } catch { failure = error; throw error }
        }
        if !done { message = EditorModel.clipboardMessage(failure) }
        return done
    }

    /// Puts the chosen settings of the selected clips back to their defaults: one undo step ("Remove attributes").
    @discardableResult
    func removeAttributes(_ attributes: ClipAttributes) -> Bool {
        let ids = selectedIDs
        guard !ids.isEmpty, !attributes.isEmpty else { return false }
        let done = edit("Remove attributes") { try $0.removeAttributes(attributes, from: ids) }
        if !done { message = "Couldn't remove them: a track is locked." }
        return done
    }

    /// The attributes the selected clip has set (for a Remove Attributes dialog).
    var selectionAttributes: ClipAttributes {
        selectedIDs.reduce(ClipAttributes()) { $0.union(project.attributesSet(on: $1)) }
    }

    // MARK: Duplicate

    /// Copies of the selected clips right after them (the end of the last one); later clips move along. One undo
    /// step; the copies are selected.
    @discardableResult
    func duplicateSelection() -> Bool {
        let ids = selectedIDs
        guard let end = project.end(ofClips: ids) else { return false }
        return duplicateClips(ids, to: end, mode: .ripple)
    }

    /// Copies of clips (with their linked and grouped clips) at `start`, `videoTracks` up and `audioTracks` down
    /// (an Option-drag: call it once, at the drop). `.overwrite` replaces what is there. One undo step
    /// ("Duplicate"); the copies are selected.
    @discardableResult
    func duplicateClips(_ ids: [UUID], to start: Time, videoTracks: Int = 0, audioTracks: Int = 0,
                        mode: PlaceMode = .overwrite) -> Bool {
        var copies: [UUID] = []
        var failure: Error?
        let done = edit("Duplicate") { p in
            do { copies = try p.duplicate(clips: ids, to: start, videoTracks: videoTracks, audioTracks: audioTracks, mode: mode) }
            catch { failure = error; throw error }
        }
        guard done else {
            message = EditorModel.clipboardMessage(failure)
            return false
        }
        select(copies)
        return true
    }

    // MARK: Groups

    /// Whether the selection can be grouped: at least two separate clips (a clip and its linked sound are one).
    var canGroupSelection: Bool {
        let clips = selectedIDs.compactMap { project.clip($0) }
        return Set(clips.map { $0.linkID ?? $0.id }).count > 1
    }

    /// Whether a selected clip is in a group.
    var selectionIsGrouped: Bool { selectedIDs.contains { project.isGrouped($0) } }

    /// Groups the selected clips: one undo step ("Group").
    @discardableResult
    func groupSelection() -> Bool {
        let ids = selectedIDs
        var failure: Error?
        let done = edit("Group") { p in
            do { _ = try p.group(ids) } catch { failure = error; throw error }
        }
        if !done { message = EditorModel.clipboardMessage(failure) }
        return done
    }

    /// Ungroups the groups the selected clips are in: one undo step ("Ungroup"). The clips stay selected.
    @discardableResult
    func ungroupSelection() -> Bool {
        let ids = selectedIDs
        let done = edit("Ungroup") { try $0.ungroup(ids) }
        if !done { message = "Couldn't ungroup: a track is locked." }
        return done
    }

    /// The clip and the clips that go with it (group and links), for showing them selected together.
    func groupedClips(of clipID: UUID) -> [Clip] { project.groupedClips(of: clipID) }

    // MARK: Moving several clips

    /// Moves the selected clips (with their links and groups) by a time and a number of tracks of their kind, as
    /// one edit (inside `beginDrag`/`endDrag` for a drag). See `Project.move(clips:by:videoTracks:audioTracks:mode:)`.
    @discardableResult
    func moveSelection(by delta: Time, videoTracks: Int = 0, audioTracks: Int = 0, mode: PlaceMode = .nearestFree) -> Bool {
        let ids = selectedIDs
        guard !ids.isEmpty else { return false }
        return edit("Move clips") { _ = try $0.move(clips: ids, by: delta, videoTracks: videoTracks, audioTracks: audioTracks, mode: mode) }
    }

    // MARK: Drag and drop between windows

    /// An item for dragging the selected clips to another window of the app (`UIDragItem(itemProvider:)`); its
    /// drop lands through `importDropped`. nil when nothing is selected.
    func dragItemProvider() -> NSItemProvider? {
        guard let board = try? project.copy(clips: selectedIDsPrimaryFirst), let data = try? board.encoded() else { return nil }
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: ClipClipboard.typeIdentifier, visibility: .ownProcess) { done in
            done(data, nil)
            return nil
        }
        return provider
    }

    /// The copied clips among items handed over by a paste control or a drop, if any.
    @MainActor
    func clipboard(in providers: [NSItemProvider]) async -> ClipClipboard? {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(ClipClipboard.typeIdentifier) }) else {
            return nil
        }
        let data: Data? = await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(forTypeIdentifier: ClipClipboard.typeIdentifier) { data, _ in
                continuation.resume(returning: data)
            }
        }
        return data.flatMap { try? ClipClipboard.decode($0) }
    }
}
