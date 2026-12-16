import EditorCore
import Foundation

// Proxies, optimised media and media housekeeping. The work is `MediaManager`'s (Engine/Proxies/); screens call
// these and observe `model.mediaManager` for progress (`proxyStatuses`, `optimizing`, `variableFrameRate`).
extension EditorModel {
    // MARK: Proxies

    /// When proxies are made and whether the preview plays them (`ProxyMode`). Remembered on this device for every
    /// project; export always reads the original files.
    var proxyMode: ProxyMode {
        get { ProxyMode.saved }
        set {
            guard newValue != ProxyMode.saved else { return }
            objectWillChange.send()
            ProxyMode.saved = newValue
            mediaManager.modeChanged(to: newValue)
        }
    }

    /// Where a media item's proxy is: `.none`, `.queued`, `.making(progress:)`, `.ready` or `.failed`.
    func proxyStatus(for mediaID: UUID) -> ProxyStatus { mediaManager.status(mediaID) }

    /// Makes proxies for these media items (videos only; ones ready or on their way are left alone), whatever
    /// `proxyMode` says. They are played only while `proxyMode` isn't `.off`.
    func makeProxies(for mediaIDs: [UUID]) { mediaManager.make(mediaIDs) }

    /// Stops making proxies and removes every proxy of this project's media. The preview plays the originals.
    func deleteProxies() { mediaManager.deleteProxies() }

    /// Which file the preview reads for each media item: its proxy where one is ready and proxies are on.
    var previewMedia: MediaResolver { mediaManager.previewResolver(proxyMode).rendering(renderCache.renderedUnits()) }

    // MARK: Media management

    /// Every media item of the project with the clips of the timeline being edited that use it (track, clip, where
    /// on the timeline); unused items have an empty list. Every timeline: `whereUsed(_:)` (EditorModel+Bins.swift).
    var mediaUsage: [UUID: [MediaUse]] { project.mediaUsage }

    /// Takes every media item no clip uses out of the project, one undo step ("Remove unused media"). Returns how
    /// many went. Their files are removed once the project is closed (or next opened), if still unused then.
    @discardableResult
    func removeUnusedMedia() -> Int {
        var removed: [MediaItem] = []
        // On the whole project: inside a nested sequence, the main timeline's media counts as used too.
        if !rootProject.unusedMedia.isEmpty { snapshotBefore("Remove unused media") }
        guard editProject("Remove unused media", { removed = $0.removeUnusedMedia() }), !removed.isEmpty else { return 0 }
        mediaManager.markForRemoval(removed.map { ($0.fileName, $0.id) })
        return removed.count
    }

    /// Disk space this project takes: its media, its proxies, its caches (waveforms) and the rest (project file,
    /// picture). Reads the disk: ask for it when a screen shows it, not on every frame.
    var storageUsed: StorageUse { storageQuery()() }

    /// Snapshot only paths and IDs on the main thread. A large project's file walk can
    /// take longer than a frame, and the media list may change during that walk.
    private func storageQuery() -> @Sendable () -> StorageUse {
        let folder = store.folder(rootProject.id)
        let mediaFolder = library.folder
        let waveformFolder = EditorModel.waveformFolder(folder)
        let proxyFolder = mediaManager.cacheFolder
        let ids = Set(rootProject.media.map(\.id))
        return {
            let media = MediaManager.size(of: mediaFolder)
            let caches = MediaManager.size(of: waveformFolder)
            let all = MediaManager.size(of: folder)
            let proxies = MediaManager.proxyBytes(in: proxyFolder, ids: ids)
            return StorageUse(media: media, proxies: proxies, caches: caches, other: max(0, all - media - caches))
        }
    }

    @MainActor
    func measureStorage() async -> StorageUse {
        let query = storageQuery()
        return await Task.detached(priority: .utility) { query() }.value
    }

    /// Removes what can be made again: this project's proxies and waveforms. Proxies come back when the project
    /// is next opened (where `proxyMode` wants them) or with `makeProxies`; waveforms when they are next drawn.
    func clearCaches() {
        mediaManager.deleteProxies()
        waveforms.trim()
        try? FileManager.default.removeItem(at: EditorModel.waveformFolder(store.folder(rootProject.id)))
    }

    static func waveformFolder(_ projectFolder: URL) -> URL {
        projectFolder.appendingPathComponent("Waveforms", isDirectory: true)
    }

    // MARK: Optimised media

    /// Whether a video's frames come at uneven times (a phone or screen recording), which can make the preview
    /// stutter; `optimizeMedia` fixes it. Known a moment after the project opens (the frame times are sampled in
    /// the background); false until then.
    func needsOptimizing(_ mediaID: UUID) -> Bool { mediaManager.variableFrameRate[mediaID] != nil }

    /// Replaces a video's file with a constant-frame-rate copy (same length, same sound, full size), one undo step
    /// ("Optimise media"). Progress in `mediaManager.optimizing[mediaID]`. False, with `message` saying why, if it
    /// didn't happen.
    @MainActor
    @discardableResult
    func optimizeMedia(_ mediaID: UUID) async -> Bool {
        guard ownsSavedSource(), let item = project.mediaItem(mediaID), item.kind == .video else { return false }
        guard let made = await mediaManager.makeOptimized(item) else {
            if project.mediaItem(mediaID) != nil {
                message = mediaManager.optimizationTrackMismatch(mediaID)
                    ? "Couldn’t verify the audio track order or timing for \(item.name). The original recording is unchanged."
                    : "Couldn't optimise \(item.name)."
            }
            return false
        }
        // A drag takes every change into its own undo step: this waits for its end.
        while isDragging && !isGone && !Task.isCancelled { try? await Task.sleep(nanoseconds: 100_000_000) }
        let changed = !Task.isCancelled && !isGone && project.mediaItem(mediaID) == item && ownsSavedSource()
            && library.entry(mediaID)?.fileIdentity == made.sourceRevision && made.unchanged(in: library.folder)
            && edit("Optimise media") { project in
            guard let i = project.media.firstIndex(where: { $0.id == mediaID }) else { throw EditError.outOfRange }
            try transcripts.useOptimizedCopy(mediaID, from: item.fileName, to: made.fileName)
            project.media[i].fileName = made.fileName
            project.media[i].audioStreams = made.streams
            project.media[i].frameRate = made.rate
        }
        guard changed else {
            if !Task.isCancelled { message = "Couldn’t switch to the optimised recording. The original is unchanged." }
            made.discard(in: library.folder)
            return false
        }
        mediaManager.replaced(made, of: mediaID)
        return true
    }
}
