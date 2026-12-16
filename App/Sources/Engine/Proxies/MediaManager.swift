import AVFoundation
import Combine
import EditorCore
import os

let proxyLog = Logger(subsystem: "com.destinovacall.editor", category: "proxies")

extension ProxyMode {
    private static let key = "proxyMode"

    /// The mode chosen last on this device; `.auto` until one is chosen.
    static var saved: ProxyMode {
        get { UserDefaults.standard.string(forKey: key).flatMap(ProxyMode.init(rawValue:)) ?? .auto }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}

/// The open project's proxies, optimised copies and media housekeeping. Used from the main thread; the work itself
/// runs in the background, one proxy at a time (making several at once only heats the device and slows editing).
///
/// Proxies live in one cache folder for the whole app (`Library/Caches/Proxies`), named by `ProxyCacheKey`: they are
/// never part of a project's folder. Copies have their own file revisions even if the media IDs match.
/// A proxy is written as `….partial.mov` and renamed when done; a partial
/// one found when the project opens was cut short (the app closed) and is made again.
final class MediaManager: ObservableObject {
    /// Each media item's proxy; an item not listed has none (`.none`).
    @Published private(set) var proxyStatuses: [UUID: ProxyStatus] = [:]
    /// Videos whose frames come at uneven times (`EditorModel.needsOptimizing`), with the rate a copy would have.
    @Published private(set) var variableFrameRate: [UUID: FrameRate] = [:]
    /// Optimised copies being made, with their progress 0…1.
    @Published private(set) var optimizing: [UUID: Double] = [:]

    static let sharedCacheFolder: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("Proxies", isDirectory: true)
    }()

    let cacheFolder: URL
    private let library: MediaLibrary
    private let projectFolder: URL
    private weak var model: EditorModel?
    private var subscription: AnyCancellable?
    /// The project's media as last seen.
    private var media: [MediaItem] = []
    /// True once the project's media is open (`projectOpened`): before, changes are only remembered.
    private var started = false
    private var traits: [UUID: VideoTraits] = [:]
    /// Ready proxies, opened: what the preview reads (`previewResolver`).
    private var proxies: [UUID: (original: AVURLAsset, media: MediaLibrary.Loaded)] = [:]
    private var queue: [UUID] = []
    private var cacheGeneration = UUID()
    private var checking: [UUID: UUID] = [:]
    private var running: (id: UUID, flag: JobFlag)?
    private var optimizeFlags: [UUID: JobFlag] = [:]
    private var trackMismatches = Set<UUID>()
    private var timingChecked: Set<UUID> = []
    /// Export-only models never attach to the editor and must never clean up its files.
    private let editorID = UUID()
    private var cleanup: (holds: ExportSourceHolds, project: UUID)?

    init(library: MediaLibrary, projectFolder: URL, cacheFolder: URL = MediaManager.sharedCacheFolder) {
        self.library = library
        self.projectFolder = projectFolder
        self.cacheFolder = cacheFolder
    }

    deinit {
        // The model is gone, so no undo can bring removed files back. Only those still unused by the project as it
        // was last seen (and saved) go.
        for flag in optimizeFlags.values { flag.cancel() }
        running?.flag.cancel()
        editorReleased()
    }

    /// Follows the model's project. Called once, at the end of the model's init.
    func attach(to model: EditorModel) {
        self.model = model
        let projectID = model.rootProject.id
        cleanup = (model.store.exportSources, projectID)
        model.store.exportSources.opened(editorID, project: projectID)
        media = model.project.media
        var names: [UUID: String] = [:]
        subscription = model.$history
            .map(\.project.media)
            .removeDuplicates()
            .sink { [weak self] media in
                // History publishes before projectChanged rebuilds playback. Switch the sources
                // now, leaving published status changes and disk reads until after the edit.
                for item in media where names[item.id] != item.fileName {
                    if self?.running?.id == item.id { self?.running?.flag.cancel() }
                    self?.checking[item.id] = nil
                    self?.library.selectSource(item)
                    self?.library.reversed.forget(item.id)
                    self?.proxies[item.id] = nil
                }
                names = Dictionary(media.map { ($0.id, $0.fileName) }, uniquingKeysWith: { a, _ in a })
                DispatchQueue.main.async { self?.mediaChanged(media) }
            }
    }

    var mode: ProxyMode { ProxyMode.saved }

    // MARK: Opening and following the project

    /// The project's media is open: finds the proxies made before, remakes cut-short ones and queues what the mode
    /// wants.
    func projectOpened(_ media: [MediaItem]) {
        self.media = media
        started = true
        if model?.history.canUndo != true && model?.history.canRedo != true { sweep() }
        consider(media.filter { $0.kind == .video })
    }

    private func mediaChanged(_ new: [MediaItem]) {
        let old = Dictionary(media.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        media = new
        guard started else { return }
        let now = Set(new.map(\.id))
        for id in old.keys where !now.contains(id) { forget(id) }
        var fresh: [MediaItem] = []
        for item in new {
            if let before = old[item.id] {
                guard before.fileName != item.fileName else { continue }
                forget(item.id)
            }
            guard item.kind == .video || item.kind == .audio, !item.fileName.isEmpty else { continue }
            fresh.append(item)
        }
        guard !fresh.isEmpty else { return }
        let generation = UUID()
        for item in fresh { checking[item.id] = generation }
        Task { @MainActor [weak self] in
            guard let library = self?.library else { return }
            let checks = await library.checkSources(fresh, restoring: true)
            guard let self, !Task.isCancelled, let model, !model.isGone else { return }
            var videos: [MediaItem] = [], changed: [MediaLibrary.SourceCheck] = []
            for check in checks {
                let item = check.item
                guard checking[item.id] == generation else { continue }
                checking[item.id] = nil
                guard let live = model.rootProject.mediaItem(item.id), live.fileName == item.fileName,
                      live.kind == item.kind, live.duration == item.duration,
                      library.entry(item.id)?.loadID == check.previous else { continue }
                if let next = check.next, !next.matchesCensorTracks(of: live) { continue }
                if check.changed {
                    guard library.publish(check) else { continue }
                    changed.append(check)
                } else if check.next == nil, model.message == nil {
                    model.message = "Couldn’t open “\(item.name)”. Check its audio tracks or relink it in Project media."
                }
                if item.kind == .video, check.next != nil { videos.append(live) }
            }
            if !changed.isEmpty { sourcesChanged(changed) }
            if !videos.isEmpty { consider(videos) }
        }
    }

    /// In-place restore may keep both the project and the filenames unchanged.
    /// No history publication can be relied upon to drop these old assets.
    @MainActor
    func sourcesChanged(_ changes: [MediaLibrary.SourceCheck], restoring: Bool = false, needsReload: Bool = true) {
        guard !changes.isEmpty, let model, !model.isGone else { return }
        var videos: [MediaItem] = []
        for check in changes {
            let item = check.item
            forget(item.id, refresh: false)
            if check.replacedFile {
                do {
                    try model.removeRecordingAnalysis(item.id, in: model.analysisFolder)
                } catch {
                    model.message = "Couldn’t clear previous scene and highlight analysis for “\(item.name)”. Check any suggested cuts."
                }
            }
            model.analysisAudio.forget(item.id)
            model.waveforms.sourceReopened(item)
            if check.next == nil, !item.fileName.isEmpty, model.message == nil {
                model.message = "The recording or audio tracks for “\(item.name)” changed. Relink it in Project media."
            }
            if restoring, check.next != nil, item.kind == .video { videos.append(item) }
        }
        model.sourcePlayback?.stop()
        model.objectWillChange.send()
        if started {
            if needsReload { model.reloadPreview(immediately: true) }
            if !videos.isEmpty { consider(videos) }
        }
    }

    /// A UUID survives relink and Undo. The deferred media list alone can still
    /// describe the previous file while a completion runs on the main queue.
    private func isCurrent(_ item: MediaItem) -> Bool {
        guard media.contains(where: { $0.id == item.id && $0.fileName == item.fileName }),
              library.entry(item.id)?.asset.url.standardizedFileURL == library.url(item).standardizedFileURL else { return false }
        if let model { return model.rootProject.mediaItem(item.id)?.fileName == item.fileName }
        return true
    }

    /// Finds each video's finished proxy, or queues one where a partial one was left or the mode wants it; checks
    /// frame timing.
    private func consider(_ items: [MediaItem]) {
        let generation = cacheGeneration
        let partials = Set(cacheFiles().filter {
            ProxyCacheKey.isPartial($0) && !ProxyPublication.belongsToCurrentProcess($0)
        }.compactMap(ProxyCacheKey.mediaID(of:)))
        for item in items where item.kind == .video {
            Task { @MainActor in
                guard isCurrent(item), let entry = library.entry(item.id), let track = entry.video,
                      let traits = await ProxyMaker.traits(of: track) else { return }
                guard isCurrent(item), library.entry(item.id)?.asset === entry.asset else { return }
                self.traits[item.id] = traits
                checkTiming(item)
                guard generation == cacheGeneration else { return }
                if await openFinished(item) { return }
                guard generation == cacheGeneration, !status(item.id).isBusy,
                      isCurrent(item) else { return }
                if partials.contains(item.id) {
                    removeCacheFiles(of: item.id, partialOnly: true)
                    if mode.usesProxies { enqueue(item.id) }
                } else if ProxyPolicy.wantsProxy(traits, mode: mode) {
                    enqueue(item.id)
                }
            }
        }
    }

    // MARK: Proxies

    private var reloadPending = false

    /// Rebuilds the player's timeline once for any number of changes in a row (several proxies found at opening).
    private func reloadPreview() {
        guard !reloadPending else { return }
        reloadPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reloadPending = false
            self.model?.reloadPreview()
        }
    }

    func status(_ id: UUID) -> ProxyStatus {
        if proxyStatuses[id] == .ready, let proxy = proxies[id], let current = library.entry(id),
           current.asset !== proxy.original { return .none }
        return proxyStatuses[id] ?? .none
    }

    /// Which file the preview reads for each item: its proxy where one is ready and proxies are on.
    func previewResolver(_ mode: ProxyMode) -> MediaResolver {
        let base = MediaResolver.originals(library)
        guard mode.usesProxies, !proxies.isEmpty else { return base }
        let ready = proxies
        return base.preferring { id in
            guard let proxy = ready[id] else { return nil }
            // Preserve a detached proxy, but never pair its previous audio
            // tracks with a newly opened recording at the same URL.
            if let current = base.entry(id), current.asset !== proxy.original { return nil }
            return proxy.media
        }
    }

    /// Queues proxies for these items (videos that have none and aren't being made), whatever the mode.
    func make(_ ids: [UUID]) {
        for id in ids {
            guard let item = media.first(where: { $0.id == id }), item.kind == .video else { continue }
            switch status(id) {
            case .ready, .queued, .making: continue
            case .none, .failed: enqueue(id)
            }
        }
    }

    /// Stops making and removes every proxy of the project's media.
    func deleteProxies() {
        cacheGeneration = UUID()
        queue.removeAll()
        running?.flag.cancel()
        let ids = Set(media.map(\.id))
        for name in cacheFiles() {
            guard !ProxyPublication.belongsToCurrentProcess(name), let id = ProxyCacheKey.mediaID(of: name),
                  ids.contains(id), ProxyCacheKey.belongs(name, to: id) else { continue }
            try? FileManager.default.removeItem(at: cacheFolder.appendingPathComponent(name))
        }
        let had = !proxies.isEmpty
        proxies.removeAll()
        proxyStatuses.removeAll()
        if had { reloadPreview() }
    }

    /// The setting changed: what the new mode wants is queued, and the preview follows.
    func modeChanged(to mode: ProxyMode) {
        if mode == .off {
            // Off makes nothing by itself: what was waiting is dropped.
            for id in queue { proxyStatuses[id] = nil }
            queue.removeAll()
            running?.flag.cancel()
        } else {
            for (id, t) in traits where ProxyPolicy.wantsProxy(t, mode: mode) && status(id) == ProxyStatus.none { enqueue(id) }
        }
        reloadPreview()
    }

    private func enqueue(_ id: UUID) {
        // A canceled writer still owns its scratch file until finish(). Let a
        // new request for the same ID wait behind it.
        guard !queue.contains(id) else { return }
        if let running, running.id == id, !running.flag.isCancelled { return }
        queue.append(id)
        proxyStatuses[id] = .queued
        pump()
    }

    /// The item is gone from the project (or its file changed): stops its work and forgets its proxy.
    private func forget(_ id: UUID, refresh: Bool = true) {
        checking[id] = nil
        queue.removeAll { $0 == id }
        if running?.id == id { running?.flag.cancel() }
        optimizeFlags[id]?.cancel()
        if proxies.removeValue(forKey: id) != nil, refresh { reloadPreview() }
        proxyStatuses[id] = nil
        traits[id] = nil
        variableFrameRate[id] = nil
        timingChecked.remove(id)
    }

    /// Starts the next proxy when none is being made.
    private func pump() {
        guard running == nil, !queue.isEmpty else { return }
        let id = queue.removeFirst()
        guard let item = media.first(where: { $0.id == id }), isCurrent(item),
              let entry = library.entry(id), let track = entry.video else {
            proxyStatuses[id] = .failed
            pump()
            return
        }
        let flag = JobFlag()
        running = (id, flag)
        proxyStatuses[id] = .making(progress: 0)
        let known = traits[id]
        Task { @MainActor in
            var read = known
            if read == nil { read = await ProxyMaker.traits(of: track) }
            // The name says whether it is an HDR proxy, so it is known only with the traits.
            guard let traits = read, let revision = entry.fileIdentity,
                  await MediaFileIdentity.read(entry.asset.url) == revision else {
                finish(id, flag, nil, cancelled: flag.isCancelled)
                return
            }
            guard !flag.isCancelled, isCurrent(item), library.entry(id)?.asset === entry.asset else {
                finish(id, flag, nil, cancelled: true)
                return
            }
            let finalURL = cacheFolder.appendingPathComponent(MediaDerivativeKey.proxy(item, revision: revision, hdr: traits.isHDR))
            if self.traits[id] == nil { self.traits[id] = traits }
            let publication = ProxyPublication(finalURL)
            defer { publication.discard() }
            try? FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
            let progress = MediaReadProgress.reporter { [weak self] p in
                guard let self, !flag.isCancelled, self.running?.flag === flag else { return }
                self.proxyStatuses[id] = .making(progress: p)
            }
            let result: Result<Void, Error>
            do {
                try await MediaReadWorker().proxy(entry.asset, id: track.trackID, traits: traits,
                                                  to: publication.partial, flag: flag, progress: progress)
                result = .success(())
            } catch {
                result = .failure(error)
            }
            // Cancellation can land after encoding succeeds but before this task
            // resumes. Leave every finished proxy alone in that case.
            let verified = await MediaFileIdentity.read(entry.asset.url) == revision
            guard verified, !flag.isCancelled, isCurrent(item), library.entry(id)?.asset === entry.asset else {
                finish(id, flag, nil, cancelled: true)
                return
            }
            switch result {
            case .success:
                if !flag.isCancelled, publication.publish() {
                    let opened = await openProxy(finalURL, for: id)
                    finish(id, flag, opened, cancelled: flag.isCancelled || !isCurrent(item) || library.entry(id)?.asset !== entry.asset)
                } else {
                    finish(id, flag, nil, cancelled: flag.isCancelled)
                }
            case .failure(let error):
                proxyLog.error("Proxy failed: \(String(describing: error), privacy: .private)")
                finish(id, flag, nil, cancelled: flag.isCancelled)
            }
        }
    }

    private func finish(_ id: UUID, _ flag: JobFlag, _ proxy: MediaLibrary.Loaded?, cancelled: Bool) {
        guard running?.id == id, running?.flag === flag else { return }
        running = nil
        // Still part of the project (not forgotten meanwhile)?
        if !cancelled, !flag.isCancelled, media.contains(where: { $0.id == id }) {
            if let proxy, let original = library.entry(id)?.asset {
                proxies[id] = (original, proxy)
                proxyStatuses[id] = .ready
                if mode.usesProxies { reloadPreview() }
            } else {
                proxyStatuses[id] = .failed
            }
        } else if !queue.contains(id), proxyStatuses[id]?.isBusy == true {
            proxyStatuses[id] = nil
        }
        pump()
    }

    /// Opens an item's finished proxy, if there is one. True if it is ready.
    @MainActor
    private func openFinished(_ item: MediaItem) async -> Bool {
        guard let entry = library.entry(item.id), let revision = entry.fileIdentity else { return false }
        let name = MediaDerivativeKey.proxy(item, revision: revision, hdr: traits[item.id]?.isHDR ?? false)
        let url = cacheFolder.appendingPathComponent(name)
        guard let identity = MediaFileIdentity.readOnWorker(url) else { return false }
        let generation = cacheGeneration
        let opened = await openProxy(url, for: item.id)
        guard generation == cacheGeneration, !status(item.id).isBusy,
              isCurrent(item), library.entry(item.id)?.asset === entry.asset else { return false }
        guard let proxy = opened else {
            // Never remove another window’s replacement during this probe.
            if MediaFileIdentity.readOnWorker(url) == identity,
               MediaFileIdentity.readOnWorker(entry.asset.url) == revision {
                try? FileManager.default.removeItem(at: url)
            }
            return false
        }
        proxies[item.id] = (entry.asset, proxy)
        proxyStatuses[item.id] = .ready
        if mode.usesProxies { reloadPreview() }
        return true
    }

    /// A proxy as the builder reads it: the proxy's picture with the original's sound, turn and length, so
    /// nothing about timing or placement differs from the original.
    func openProxy(_ url: URL, for id: UUID) async -> MediaLibrary.Loaded? {
        guard let original = library.entry(id), let source = original.fileIdentity,
              let revision = await MediaFileIdentity.read(url) else { return nil }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let size = try? await track.load(.naturalSize) else { return nil }
        // An older proxy can round a VFR sample or finish before the
        // original audio. Never advertise the original duration on a
        // shorter track or switch clocks as preview quality changes.
        let hold = await PictureHold.load(track)
        guard let sourceTrack = original.video, let span = original.hold.track, hold.track == span,
              let scale = try? await sourceTrack.load(.naturalTimeScale), scale > 0,
              let proxyScale = try? await track.load(.naturalTimeScale), proxyScale > 0, proxyScale % scale == 0,
              let inputColor = await MediaLibrary.colorInfo(of: sourceTrack),
              inputColor.acceptsVideoCopy(await MediaLibrary.colorInfo(of: track)),
              await MediaFileIdentity.read(url) == revision,
              MediaFileIdentity.readOnWorker(original.asset.url) == source,
              library.entry(id)?.asset === original.asset else { return nil }
        // Every sound track comes from the original (proxies have none of their own).
        return MediaLibrary.Loaded(asset: asset, video: track, audio: original.audio, naturalSize: size,
                                   preferredTransform: original.preferredTransform, length: original.length,
                                   audioTracks: original.audioTracks, fileIdentity: revision,
                                   hold: hold)
    }

    private func cacheFiles() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: cacheFolder.path)) ?? []
    }

    private func removeCacheFiles(of id: UUID, partialOnly: Bool) {
        for name in cacheFiles() where ProxyCacheKey.belongs(name, to: id) && (!partialOnly || ProxyCacheKey.isPartial(name)) {
            guard !ProxyPublication.belongsToCurrentProcess(name) else { continue }
            try? FileManager.default.removeItem(at: cacheFolder.appendingPathComponent(name))
        }
    }

    /// Bytes the project's proxies take (finished and partial).
    func proxyBytes() -> Int64 {
        Self.proxyBytes(in: cacheFolder, ids: Set(media.map(\.id)))
    }

    static func proxyBytes(in cacheFolder: URL, ids: Set<UUID>) -> Int64 {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: cacheFolder.path)) ?? []
        return names.reduce(Int64(0)) { sum, name in
            guard let id = ProxyCacheKey.mediaID(of: name), ids.contains(id) else { return sum }
            return sum + MediaManager.size(of: cacheFolder.appendingPathComponent(name))
        }
    }

    // MARK: Variable frame rate

    /// Samples a video's frame times in the background once, and remembers it if they are uneven.
    @MainActor
    private func checkTiming(_ item: MediaItem) {
        guard item.kind == .video, !timingChecked.contains(item.id), let entry = library.entry(item.id),
              let track = entry.video else { return }
        timingChecked.insert(item.id)
        let id = item.id
        let asset = entry.asset, videoID = track.trackID
        Task { @MainActor [weak self] in
            guard let rate = await MediaReadWorker().timing(asset, id: videoID),
                  let self, self.isCurrent(item), self.library.entry(id)?.asset === asset else { return }
            self.variableFrameRate[id] = rate
        }
    }

    func optimizationTrackMismatch(_ id: UUID) -> Bool { trackMismatches.contains(id) }

    /// Makes the constant-rate copy of a video in the project's media folder. Returns its file name, or nil
    /// (cancelled, or it failed).
    @MainActor
    func makeOptimized(_ item: MediaItem) async -> OptimizedMedia? {
        trackMismatches.remove(item.id)
        guard optimizing[item.id] == nil, let entry = library.entry(item.id), let video = entry.video else { return nil }
        let saved = item.audioStreams ?? []
        let ids = entry.streams.map { Int($0.trackID) }
        guard entry.asset.url.standardizedFileURL == library.url(item).standardizedFileURL,
              !item.hasAudio || !saved.isEmpty, MediaOptimizer.matchesSource(saved, ids: ids) else {
            trackMismatches.insert(item.id)
            return nil
        }
        guard let source = entry.fileIdentity, !Task.isCancelled,
              MediaFileIdentity.readOnWorker(entry.asset.url) == source else { return nil }
        let flag = JobFlag()
        optimizeFlags[item.id] = flag
        optimizing[item.id] = 0
        defer {
            optimizeFlags[item.id] = nil
            optimizing[item.id] = nil
        }
        let rate: FrameRate
        if let known = variableFrameRate[item.id] {
            rate = known
        } else {
            rate = item.frameRate ?? .fps30
        }
        let traits: VideoTraits
        if let known = self.traits[item.id] {
            traits = known
        } else if let read = await ProxyMaker.traits(of: video) {
            traits = read
        } else { return nil }
        guard !flag.isCancelled, !Task.isCancelled,
              let sourceRanges = await MediaOptimizer.audioRanges(entry.streams),
              let picture = try? await video.load(.timeRange),
              picture.start.isNumeric, picture.end.isNumeric, picture.duration > .zero else { return nil }
        let audioEnd = sourceRanges.map(\.end).max() ?? .zero
        let name = UUID().uuidString + ".mov"
        // A crash or disk-full writer must not leave half a movie in the
        // project. Verify the private copy before an exclusive same-volume move.
        let files = FileManager.default
        guard let scratch = try? files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                           appropriateFor: library.folder, create: true) else { return nil }
        defer { try? files.removeItem(at: scratch) }
        let url = scratch.appendingPathComponent(name)
        let id = item.id
        let progress = MediaReadProgress.reporter { [weak self] p in
            guard let self, !flag.isCancelled, self.optimizeFlags[id] === flag else { return }
            self.optimizing[id] = p
        }
        let asset = entry.asset, videoID = video.trackID, audioIDs = entry.streams.map(\.trackID)
        do {
            try await withTaskCancellationHandler {
                try await MediaReadWorker().optimize(asset, id: videoID, audioIDs: audioIDs,
                                                     names: MediaOptimizer.trackNames(saved), traits: traits,
                                                     audioEnd: audioEnd, rate: rate, to: url, flag: flag, progress: progress)
            } onCancel: {
                flag.cancel()
            }
        } catch {
            if !flag.isCancelled { proxyLog.error("Optimising failed: \(String(describing: error), privacy: .private)") }
            return nil
        }
        guard !flag.isCancelled, !Task.isCancelled,
              let written = MediaFileIdentity.readOnWorker(url), written.byteCount > 0 else { return nil }
        // An audio tail can outlast the picture. Check the picture itself, not
        // just the movie duration or audio streams (a silent video has none).
        let copy = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try? await copy.loadTracks(withMediaType: .video).first,
              let span = try? await track.load(.timeRange), span.start.isNumeric, span.end.isNumeric,
              span.duration > .zero, abs((span.start - picture.start).seconds) <= rate.frame.seconds,
              (picture.end - span.end).seconds <= rate.frame.seconds else { return nil }
        // Optimization replaces the original for future exports. Never
        // adopt a copy with a different HDR signal or display orientation.
        guard let inputColor = await MediaLibrary.colorInfo(of: video),
              inputColor.acceptsVideoCopy(await MediaLibrary.colorInfo(of: track)),
              let transform = try? await track.load(.preferredTransform),
              Compositor.orientation(transform) == Compositor.orientation(entry.preferredTransform) else {
            proxyLog.error("Optimized picture did not preserve source colour or orientation")
            return nil
        }
        // The writer may assign different IDs even when copying every sample.
        let tracks = try? await copy.loadTracks(withMediaType: .audio)
        let output = await MediaLibrary.audioStreams(of: tracks ?? [])
        let outputRanges = await MediaOptimizer.audioRanges(tracks ?? [])
        withExtendedLifetime(copy) {}
        guard tracks != nil, let outputRanges, MediaOptimizer.matchesTiming(sourceRanges, output: outputRanges),
              let current = library.entry(item.id), current.asset === entry.asset,
              current.streams.map({ Int($0.trackID) }) == ids,
              let streams = MediaOptimizer.verifiedStreams(saved, output: output) else {
            trackMismatches.insert(id)
            return nil
        }
        guard !flag.isCancelled, !Task.isCancelled,
              MediaFileIdentity.readOnWorker(entry.asset.url) == source,
              MediaFileIdentity.readOnWorker(url) == written,
              let installed = try? await MediaImportStorage.install(url, at: library.folder.appendingPathComponent(name),
                                                                   moving: true) else { return nil }
        let result = OptimizedMedia(original: item.fileName, sourceRevision: source, fileName: name,
                                    revision: installed, rate: rate, streams: streams)
        guard !flag.isCancelled, !Task.isCancelled, result.unchanged(in: library.folder),
              library.entry(id)?.asset === entry.asset else {
            result.discard(in: library.folder)
            return nil
        }
        return result
    }

    /// The optimised copy took the item's place. Both files wait: whichever the project uses when it closes stays
    /// (an undo may bring the old one back), the other is removed.
    func replaced(_ copy: OptimizedMedia, of id: UUID) {
        variableFrameRate[id] = nil
        guard cleanup != nil else { return }
        var pending = Self.readPending(projectFolder)
        pending[copy.original] = PendingRemoval(id: id, revision: copy.sourceRevision.renderToken, optimization: true)
        pending[copy.fileName] = PendingRemoval(id: id, revision: copy.revision.renderToken, optimization: true)
        Self.writePending(pending, projectFolder)
    }

    // MARK: Removed files

    /// Files of media taken out of the project. They stay until the model closes for good (undo may bring the
    /// items back), and are removed then or when the project is next opened, if still unused.
    private struct PendingRemoval: Codable {
        let id: UUID
        let revision: String
        let optimization: Bool
    }

    private func revision(_ name: String) -> String? {
        guard !name.isEmpty, !name.utf8.contains(0x2f), !name.utf8.contains(0x5c),
              !name.utf8.contains(0), ZipPath.isSafe(name) else { return nil }
        let url = library.folder.appendingPathComponent(name, isDirectory: false)
        guard let file = MediaFileIdentity.readOnWorker(url), file.byteCount > 0,
              FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        return file.renderToken
    }

    func markForRemoval(_ files: [(fileName: String, mediaID: UUID)]) {
        guard cleanup != nil else { return }
        var pending = MediaManager.readPending(projectFolder)
        for (name, id) in files {
            guard let revision = revision(name) else { continue }
            pending[name] = PendingRemoval(id: id, revision: revision, optimization: false)
        }
        MediaManager.writePending(pending, projectFolder)
    }

    /// Preserve originals used by older versions when swapping an optimisation.
    /// Only decode filenames, never the historical timelines, during teardown.
    private func versionSources() throws -> Set<String> {
        struct Snapshot: Decodable {
            struct Source: Decodable { let fileName: String }
            let media: [Source]
        }
        let folder = projectFolder.appendingPathComponent(VersionIndex.folderName)
        let files: [URL]
        do { files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        var names = Set<String>()
        for url in files where url.pathExtension == "json" && UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil {
            let snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: url))
            for item in snapshot.media { names.insert(item.fileName.uppercased()) }
        }
        return names
    }

    /// Backgrounding calls close(), but the window can still undo. Only release()
    /// or final teardown gives up this editor's hold on the project.
    func editorReleased() {
        guard let cleanup else { return }
        sweep()
        cleanup.holds.released(editorID, project: cleanup.project)
        self.cleanup = nil
    }

    private func sweep() {
        guard let cleanup else { return }
        cleanup.holds.sweep(project: cleanup.project, editor: editorID) { queueNames in
            let files = FileManager.default
            func type(_ url: URL) -> FileAttributeType? {
                (try? files.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
            }
            let savedURL = projectFolder.appendingPathComponent("project.json")
            guard type(projectFolder) == .typeDirectory, type(library.folder) == .typeDirectory,
                  type(Self.pendingFile(projectFolder)) == .typeRegular else { return }
            var pending = Self.readPending(projectFolder)
            // A failed save can leave the only playable edit in project.json.
            guard !pending.isEmpty, type(savedURL) == .typeRegular,
                  let data = try? Data(contentsOf: savedURL), let saved = try? ProjectFile.decode(data),
                  saved.id == cleanup.project else { return }
            let current = model?.rootProject.media ?? media
            let used = Set(current.map { $0.fileName.uppercased() })
            let savedNames = Set(saved.media.map { $0.fileName.uppercased() })
            let ids = Set(current.map(\.id)).union(saved.media.map(\.id))
            let recorded = pending
            let versions = pending.values.contains(where: \.optimization) ? try? versionSources() : []
            for (name, record) in recorded {
                let key = name.uppercased(), id = record.id
                guard !used.contains(key), !savedNames.contains(key), !queueNames.contains(key) else { continue }
                if record.optimization {
                    guard versions?.contains(key) == false else { continue }
                    // Undo can leave either side in use. Never discard the other
                    // if the chosen source was evicted, truncated or replaced.
                    guard let live = current.first(where: { $0.id == id })?.fileName,
                          live == saved.mediaItem(id)?.fileName,
                          let survivor = recorded[live], survivor.id == id, survivor.optimization,
                          revision(live) == survivor.revision else { continue }
                }
                guard revision(name) == record.revision else { continue }
                let file = library.folder.appendingPathComponent(name, isDirectory: false)
                do { try files.removeItem(at: file) } catch { continue }
                pending[name] = nil
                if !ids.contains(id) { removeCacheFiles(of: id, partialOnly: false) }
            }
            // Keep the identity of a survivor as long as a paused export,
            // version or another pending removal can still need its counterpart.
            let waiting = Set(pending.compactMap { name, record in
                used.contains(name.uppercased()) && savedNames.contains(name.uppercased()) ? nil : record.id
            })
            pending = pending.filter { waiting.contains($0.value.id) }
            Self.writePending(pending, projectFolder)
        }
    }

    private static func pendingFile(_ folder: URL) -> URL { folder.appendingPathComponent("removed-media.json") }

    // A legacy name-only entry cannot prove which physical file is safe to remove.
    private static func readPending(_ folder: URL) -> [String: PendingRemoval] {
        guard let data = try? Data(contentsOf: pendingFile(folder)),
              let saved = try? JSONDecoder().decode([String: PendingRemoval].self, from: data) else { return [:] }
        return saved
    }

    private static func writePending(_ pending: [String: PendingRemoval], _ folder: URL) {
        let file = pendingFile(folder)
        if pending.isEmpty {
            try? FileManager.default.removeItem(at: file)
        } else if let data = try? JSONEncoder().encode(pending) {
            try? data.write(to: file, options: .atomic)
        }
    }

    // MARK: Sizes

    static func size(of url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return 0 }
        if values.isDirectory == true {
            guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys)) else { return 0 }
            var total: Int64 = 0
            for case let file as URL in walker {
                guard let v = try? file.resourceValues(forKeys: keys), v.isDirectory != true else { continue }
                total += Int64(v.totalFileAllocatedSize ?? v.fileSize ?? 0)
            }
            return total
        }
        return Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
    }
}
