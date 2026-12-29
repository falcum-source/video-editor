import AVFoundation
import Combine
import EditorCore
import os
import UIKit

let renderCacheLog = Logger(subsystem: "com.destinovacall.editor", category: "render-cache")

/// When the render cache renders by itself. A device setting (UserDefaults), not saved in the project.
enum AutoRender: String, CaseIterable, Identifiable, Sendable {
    /// Only when asked (`renderInToOut`, `renderAll`).
    case off
    /// Also every heavy stretch, once nothing has been edited or played for a few seconds.
    case whenIdle

    var id: String { rawValue }
    var title: String { self == .off ? "Off" : "When idle" }

    private static let key = "renderCacheAuto"
    static var saved: AutoRender {
        get { UserDefaults.standard.string(forKey: key).flatMap(AutoRender.init(rawValue:)) ?? .off }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}

/// The open project's render cache (like Premiere's render files): renders heavy stretches in the background, one
/// unit at a time, most wanted first (around the playhead), and gives the preview the finished files to play
/// (`renderedUnits`, through `EditorModel.previewMedia`). Used from the main thread; observe it for the render bar.
///
/// It stops while a drag goes on, while a heavy stretch that isn't rendered plays (both want the graphics chip
/// and the decoders), while exporting, in the background and when the device is hot; it doesn't start by itself in
/// Low Power Mode.
final class RenderCacheController: ObservableObject {
    /// The bar over the timeline (`EditorModel.renderStatus`).
    @Published private(set) var bar: [RenderBarSegment] = []
    /// The unit being rendered and how far it is, 0…1; nil when nothing renders.
    @Published private(set) var current: (range: TimeRange, progress: Double)? = nil
    /// Bytes this project's files take, and every project's (refreshed after each file and each delete).
    @Published private(set) var bytes: Int64 = 0
    @Published private(set) var totalBytes: Int64 = 0
    /// Units asked for or (when idle) wanted that aren't rendered yet.
    @Published private(set) var waiting = 0
    @Published var auto: AutoRender = .saved {
        didSet {
            AutoRender.saved = auto
            tick()
        }
    }

    /// The most the cache may take on this device (every project together); the files used longest ago go first.
    static var limitBytes: Int64 {
        get {
            let gb = UserDefaults.standard.double(forKey: limitKey)
            return Int64((gb > 0 ? gb : defaultLimitGB) * 1_000_000_000)
        }
        set { UserDefaults.standard.set(Double(max(newValue, 0)) / 1_000_000_000, forKey: limitKey) }
    }
    static let defaultLimitGB = 5.0
    private static let limitKey = "renderCacheLimitGB"
    /// Changing this throws every file away: raise it whenever the compositor draws differently.
    static let rendererVersion = "r18"

    private weak var model: EditorModel?
    private let store: RenderCacheStore
    private var onDisk: Set<String> = []
    private var files: [String: RenderedFile] = [:]
    private var opening: [String: UUID] = [:]
    private var pendingOpen = RenderPrefetch()
    private var barNeedsRefresh = false
    /// Units that couldn't be rendered this time the project is open: not tried again until it is reopened.
    private var failed: Set<String> = []
    private var hdrSupport = HDRCacheSupport()
    /// Asked for by `renderInToOut` / `renderAll`.
    private var requested: Set<String> = []
    private let buildQueue = DispatchQueue(label: "editor.render-cache-build", qos: .utility)
    private var preparing: UUID?
    private let lease: RenderCacheLease
    private var sizeScan = RenderCacheScan()
    private var cleanup: RenderCacheBudget?
    private var protectedFiles: Set<String> = []
    private var job: (unit: RenderUnit, job: RenderUnitJob, task: Task<Void, Never>, format: HDRCacheFormat?)?
    /// The units last worked out (for the builds and for `followed`).
    private var plan: (project: Project, settings: RenderCacheSettings, revisions: PictureRevisions, units: [RenderUnit])?
    /// At most one passive plan is in flight. A manual render or a player build can
    /// supply the same plan before the worker returns.
    private var planning = PassivePlanning.idle

    /// Main-queue state. A memory warning invalidates the result, but the worker
    /// still holds its project snapshot until it reports back.
    enum PassivePlanning {
        case idle, running, discarding

        mutating func begin() -> Bool {
            guard self == .idle else { return false }
            self = .running
            return true
        }

        mutating func invalidate() {
            if self == .running { self = .discarding }
        }

        mutating func finish() -> Bool {
            defer { self = .idle }
            return self == .running
        }
    }

    /// The project and settings `tick` last took in.
    private var followed: (project: Project, settings: RenderCacheSettings, revisions: PictureRevisions)?
    private var followedUnits: [RenderUnit] = []
    /// The last placements a build made, pinned during a drag (`RenderedUnits.pinned`).
    private var placements: [RenderPlacement] = []
    private var activity = RenderCacheActivity(now: ProcessInfo.processInfo.systemUptime)
    private var inBackground = false
    private var timer: Timer?
    private var watching: Set<AnyCancellable> = []
    private var pausedSeeks: AnyCancellable?

    init(model: EditorModel, root: URL = RenderCacheStore.sharedRoot) {
        self.model = model
        store = RenderCacheStore(projectID: model.rootProject.id, root: root)
        lease = RenderCacheLease(store.folder)
        let shared = lease.otherFolders.contains(store.folder.standardizedFileURL.path)
        onDisk = store.hashesOnDisk(removingPartials: !shared)
        refreshBytes()
        model.player.$isPlaying.removeDuplicates().sink { [weak self] playing in
            guard let self else { return }
            // A long run is not idle time. Count from the stop and any subsequent scrubs,
            // without subscribing to display ticks during playback.
            self.activity.interacted(at: ProcessInfo.processInfo.systemUptime)
            self.pausedSeeks = nil
            if !playing, let player = self.model?.player {
                self.pausedSeeks = player.$time.dropFirst().sink { [weak self] _ in
                    self?.activity.interacted(at: ProcessInfo.processInfo.systemUptime)
                }
            }
            DispatchQueue.main.async { [weak self] in self?.tick() }
        }.store(in: &watching)
        model.exporter.$isExporting.removeDuplicates().sink { [weak self] _ in
            DispatchQueue.main.async { self?.tick() }
        }.store(in: &watching)
        let center = NotificationCenter.default
        center.publisher(for: UIApplication.didEnterBackgroundNotification).sink { [weak self] _ in
            self?.inBackground = true
            self?.tick()
        }.store(in: &watching)
        center.publisher(for: UIApplication.willEnterForegroundNotification).sink { [weak self] _ in
            self?.inBackground = false
            self?.tick()
        }.store(in: &watching)
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    deinit {
        timer?.invalidate()
        job?.job.cancel()
        job?.task.cancel()
    }

    // MARK: What the preview plays

    /// The files the player's timeline may play, for `MediaResolver.rendered`; nil when there are none.
    func renderedUnits() -> RenderedUnits? {
        guard let model, !files.isEmpty || model.isDragging else { return nil }
        let settings = self.settings(for: model.project)
        // A player build can run off-main. Capture immutable snapshots so its
        // planner cannot race the controller's next tick or read a later revision.
        let revisions = model.library.pictureRevisions
        let known = plan ?? followed.map { ($0.project, $0.settings, $0.revisions, followedUnits) }
        var units = RenderedUnits(settings: settings, files: files, plan: { project, hashing in
            if let known, known.revisions === revisions, known.settings == settings,
               LivePreviewBuild.samePlaybackInputs(known.project, project) {
                return known.units
            }
            return revisions.units(project, settings: settings, hashing: hashing)
        })
        if model.isDragging {
            units.pinned = placements
        } else {
            units.placed = { [weak self] placed in
                self?.placements = placed
                // A normal edit already rebuilt the player with these files.
                self?.activity.filesApplied()
            }
        }
        return units
    }

    /// The files' settings for a project at the preview's quality. `.auto` draws at half the project's size, so
    /// turning the device (which changes the preview's size) keeps the files.
    func settings(for project: Project) -> RenderCacheSettings {
        let scale: Double
        switch model?.player.previewQuality ?? .auto {
        case .full: scale = 1
        case .half, .auto: scale = 0.5
        case .quarter: scale = 0.25
        }
        let size = RenderCacheSettings.fileSize(projectWidth: project.settings.width, projectHeight: project.settings.height,
                                                scale: scale)
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        // Older devices could have cached an SDR fallback in an HDR project.
        let profile = project.settings.dynamicRange.isHDR ? "-main10" : ""
        return RenderCacheSettings(width: size.width, height: size.height,
                                   salt: "\(RenderCacheController.rendererVersion)-\(build)\(profile)")
    }

    /// The units of a project, kept for the last one asked (every build and the bar ask for the same).
    private func units(_ project: Project, settings: RenderCacheSettings) -> [RenderUnit] {
        let revisions = model?.library.pictureRevisions ?? .empty
        if let plan, plan.revisions === revisions, plan.settings == settings,
           LivePreviewBuild.samePlaybackInputs(plan.project, project) { return plan.units }
        if let followed, followed.revisions === revisions, followed.settings == settings,
           LivePreviewBuild.samePlaybackInputs(followed.project, project) {
            return followedUnits
        }
        let units = revisions.units(project, settings: settings)
        plan = (project, settings, revisions, units)
        return units
    }

    // MARK: Asking

    /// Renders the heavy units between the in and out marks (the whole timeline where one isn't set).
    func renderInToOut() {
        guard let model else { return }
        let project = model.project
        let range = TimeRange(start: project.inPoint ?? .zero, end: project.outPoint ?? project.duration)
        let units = self.units(project, settings: settings(for: project))
        request(RenderCachePlan.queue(units, playhead: range.start, rendered: onDisk, within: range))
    }

    /// Renders every unit with a picture in it, light ones too.
    func renderAll() {
        guard let model else { return }
        let project = model.project
        request(RenderCachePlan.queue(units(project, settings: settings(for: project)), playhead: .zero, rendered: onDisk, all: true))
    }

    /// Stops rendering what was asked for (and what is rendering now). `whenIdle` starts again by itself.
    func stop() {
        cleanup = nil
        sizeScan.cancelPruning()
        activity.interacted(at: ProcessInfo.processInfo.systemUptime)
        requested = []
        cancelJob()
        tick()
    }

    /// Deletes this project's files; the preview draws everything live again.
    func deleteFiles() {
        requested = []
        cancelJob()
        opening.removeAll()
        pendingOpen = RenderPrefetch()
        activity.filesApplied()
        waiting = 0
        store.deleteAll()
        onDisk = []
        files = [:]
        failed = []
        placements = []
        trimMemory()
        refreshBytes()
        refreshBar()
        model?.rebuildPlayer()
    }

    private func request(_ units: [RenderUnit]) {
        hdrSupport.retry()
        for unit in units { failed.remove(unit.hash); requested.insert(unit.hash) }
        tick()
    }

    // MARK: Running

    /// Looks at what changed (the project, the preview's quality, playing, dragging, exporting) and starts,
    /// pauses or stops rendering. Twice a second, and on each of those changes.
    func tick() {
        guard let model, model.isOpen else { return }
        let exporting = model.exporter.isExporting
        let busy = model.isDragging || exporting || inBackground || model.player.isPlaying
        // Planning hashes every visible layer on a cold timeline. A timer tick or a
        // quality change during replay must not do that work on the player's thread.
        if !busy, !follow(model.project) {
            // Don't resume a previous edit's render until its hashes are verified.
            preparing = nil
            job?.job.setPaused(true)
            return
        }
        guard let followed else { return }
        if barNeedsRefresh, !busy { refreshBar() }
        if !busy {
            openPending()
            trimBudget()
        }

        let now = ProcessInfo.processInfo.systemUptime
        if activity.takeUpdate(at: now, busy: busy) {
            // A file may have opened for a previous edit, or a quick quality change
            // may already have been reversed. Keep the warm item in either case.
            let wanted = followedUnits.lazy.filter { self.files[$0.hash] != nil }
            if !wanted.elementsEqual(placements, by: { $0.hash == $1.hash && $0.range == $1.range }) {
                model.rebuildPlayer()
            }
        }

        if let job, exporting || (!requested.contains(job.unit.hash) && (auto == .off || !requested.isEmpty)) {
            // A paused automatic unit must not block a different explicitly requested range.
            cancelJob()
        }
        let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
            || BackgroundWork.shared.isPaused
        // Not while playing at all: rendering shares the decoders and the graphics chip with the preview, and a
        // 1440p60 or 4K timeline needs all of both to play smoothly.
        let pause = busy || hot
        if pause { preparing = nil }
        if let job {
            // A suspended automatic render must observe the same delay as a new one.
            job.job.setPaused(pause || !canRender(at: now, requested: requested.contains(job.unit.hash)))
        }
        // Sorting a long timeline on every timer tick steals frames even with Auto Render off.
        // The current job and paused queues don't need another decision about what to run.
        guard !pause, job == nil, preparing == nil, !model.reverseProgress.isRunning else {
            if (pause || auto == .off || waiting < requested.count), waiting != requested.count {
                waiting = requested.count
            }
            return
        }
        guard canRender(at: now, requested: !requested.isEmpty) else {
            if waiting != 0 { waiting = 0 }
            return
        }
        let projectSettings = followed.project.settings
        let format = HDRCacheFormat(settings: followed.settings, frameRate: projectSettings.frameRate,
                                    range: projectSettings.dynamicRange)
        if hdrSupport.answer(for: format) == false {
            requested.removeAll()
            if waiting != 0 { waiting = 0 }
            return
        }
        let candidates = queue(followedUnits, at: now)
        if waiting != candidates.count { waiting = candidates.count }
        guard let next = candidates.first else { return }
        start(next, project: followed.project, settings: followed.settings, format: format)
    }

    private func unsupportedHDR(_ format: HDRCacheFormat) {
        hdrSupport.record(false, for: format)
        guard let model else { return }
        let project = model.project
        guard HDRCacheFormat(settings: settings(for: project), frameRate: project.settings.frameRate,
                             range: project.settings.dynamicRange) == format else { return }
        if !requested.isEmpty {
            requested.removeAll()
            if model.message == nil {
                model.message = "This device can’t cache HDR at this preview size. Playback stays live. Try a smaller preview."
            }
        }
        if waiting != 0 { waiting = 0 }
    }

    private func canRender(at now: TimeInterval, requested: Bool) -> Bool {
        activity.canRender(at: now, requested: requested,
                           automatic: auto == .whenIdle && !ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    private func queue(_ units: [RenderUnit], at now: TimeInterval) -> [RenderUnit] {
        guard let model else { return [] }
        let idle = canRender(at: now, requested: false)
        let wanted = units.filter {
            (requested.contains($0.hash) || (idle && $0.needsRender)) && !onDisk.contains($0.hash) && !failed.contains($0.hash)
        }
        return RenderCachePlan.queue(wanted, playhead: model.player.time, rendered: [], all: true)
    }

    /// A memory warning: forgets the kept unit plan (worked out again when next needed). The opened files stay:
    /// the player's timeline plays them.
    func trimMemory() {
        planning.invalidate()
        plan = nil
        preparing = nil
        // An active job still needs its eviction protection and pause handling.
        guard job == nil else { return }
        followed = nil
        followedUnits = []
    }

    /// Takes in a new project (or preview quality): new units, files to open, a job that is no longer wanted.
    private func follow(_ project: Project) -> Bool {
        let settings = self.settings(for: project)
        let revisions = model?.library.pictureRevisions ?? .empty
        if let followed, followed.revisions === revisions, followed.settings == settings,
           LivePreviewBuild.samePlaybackInputs(followed.project, project) {
            // Marking a take still restarts the quiet period for automatic rendering.
            if followed.project != project {
                self.followed = (project, settings, revisions)
                activity.interacted(at: ProcessInfo.processInfo.systemUptime)
            }
            return true
        }
        // The first pause may be immediately followed by replay. Keep a cold plan off
        // the main thread even while stopped, and never queue up every intervening edit.
        guard let plan, plan.revisions === revisions, plan.settings == settings,
              LivePreviewBuild.samePlaybackInputs(plan.project, project) else {
            guard planning.begin() else { return false }
            buildQueue.async { [weak self] in
                let units = revisions.units(project, settings: settings)
                DispatchQueue.main.async { [weak self] in
                    // A discarded plan leaves the next attempt to a normal tick.
                    guard let self, self.planning.finish() else { return }
                    guard let model = self.model, model.isOpen else { return }
                    if model.library.pictureRevisions === revisions, self.settings(for: model.project) == settings,
                       LivePreviewBuild.samePlaybackInputs(model.project, project) {
                        self.plan = (project, settings, revisions, units)
                    }
                    self.tick()
                }
            }
            return false
        }
        let qualityChanged = followed?.settings != settings || followed?.revisions !== revisions
        followed = (project, settings, revisions)
        followedUnits = plan.units
        let now = ProcessInfo.processInfo.systemUptime
        activity.interacted(at: now)
        let hashes = Set(followedUnits.map(\.hash))
        protectedFiles = hashes.union(placements.map(\.hash))
        // Changing resolution can remove a placement or reuse an already open file.
        // Neither case produces a file-open callback to refresh the preview.
        if qualityChanged && (!placements.isEmpty || hashes.contains(where: { files[$0] != nil })) {
            activity.filesChanged(at: now)
        }
        if let job, !hashes.contains(job.unit.hash) { cancelJob() }
        requested.formIntersection(hashes)
        // Bound simultaneous AVAsset metadata reads when reopening a large cached timeline.
        let wanted = hashes.filter { onDisk.contains($0) && files[$0] == nil && opening[$0] == nil }
        pendingOpen = RenderPrefetch(followedUnits, playhead: model?.player.time ?? .zero, wanted: wanted)
        refreshBar()
        return true
    }

    private func openPending() {
        guard !pendingOpen.isEmpty, let model, model.isOpen, !inBackground,
              !BackgroundWork.shared.isPaused,
              activity.canPrefetch(at: ProcessInfo.processInfo.systemUptime,
                                   busy: model.isDragging || model.player.isPlaying || model.exporter.isExporting) else { return }
        pendingOpen.resume(followedUnits, at: model.player.time)
        while let hash = pendingOpen.next(opening: opening.count) {
            guard onDisk.contains(hash), files[hash] == nil, opening[hash] == nil else { continue }
            open(hash)
        }
    }

    private func open(_ hash: String) {
        guard let expected = followed?.project.settings.dynamicRange else { return }
        let token = UUID()
        opening[hash] = token
        let store = self.store
        Task { @MainActor [weak self] in
            guard self?.opening[hash] == token else { return }
            let file = await store.open(hash)
            var compatible = true
            if let file {
                compatible = expected.acceptsRender(await MediaLibrary.colorInfo(of: file.video))
            }
            guard let self, self.opening[hash] == token else { return }
            self.opening[hash] = nil
            defer { self.openPending() }
            guard self.onDisk.contains(hash) else { return }
            if let file, compatible {
                self.files[hash] = file
                DispatchQueue.global(qos: .utility).async { store.markUsed([hash]) }
                self.activity.filesChanged(at: ProcessInfo.processInfo.systemUptime)
            } else {
                if !compatible {
                    // A writer can accept settings but drop the HDR tags.
                    // Play the live picture and avoid an idle retry loop.
                    renderCacheLog.error("Rendered preview did not preserve project colour")
                    self.failed.insert(hash)
                }
                self.onDisk.remove(hash)
                store.delete(hash)
            }
            // Batch completions into the next tick. Rebuilding the entire player for
            // every file makes reopening a fully rendered timeline quadratic.
            self.barNeedsRefresh = true
        }
    }

    private func start(_ unit: RenderUnit, project: Project, settings: RenderCacheSettings, format: HDRCacheFormat?) {
        guard let model, let revisions = followed?.revisions,
              revisions === model.library.pictureRevisions else { return }
        // File checks and constructing every lane of a long composition can span several
        // display frames. Only hand the result to the writer if the same edit is still idle.
        let library = model.library, filler = model.filler, store = self.store
        let token = UUID()
        preparing = token
        let support = hdrSupport
        buildQueue.async { [weak self] in
            let made: RenderUnitJob?
            let supported = support.check(format, probe: RenderUnitJob.supportsMain10)
            if supported != false,
               Self.sourcesReady(project, range: unit.range, library: library),
               let built = CompositionBuilder.build(project, library: library, filler: filler) {
                made = try? RenderUnitJob(unit: unit, built: built, settings: settings,
                                          frameRate: project.settings.frameRate, store: store)
            } else {
                made = nil
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.preparing == token else { return }
                self.preparing = nil
                guard let model = self.model, model.isOpen, !model.isDragging, !model.player.isPlaying,
                      !model.exporter.isExporting, !self.inBackground, !BackgroundWork.shared.isPaused,
                      model.library.pictureRevisions === revisions,
                      !model.reverseProgress.isRunning, self.settings(for: project) == settings,
                      // A mark can land before the next idle tick. Only an explicit
                      // render may start right away across such a change.
                      model.project == project || (self.requested.contains(unit.hash) &&
                          LivePreviewBuild.samePlaybackInputs(model.project, project)),
                      self.canRender(at: ProcessInfo.processInfo.systemUptime,
                                     requested: self.requested.contains(unit.hash)) else { return }
                if let format, supported == false {
                    self.unsupportedHDR(format)
                    return
                }
                self.hdrSupport.record(supported, for: format)
                guard let made else {
                    self.failed.insert(unit.hash)
                    self.requested.remove(unit.hash)
                    return
                }
                self.run(made, format: format)
            }
        }
    }

    private func run(_ made: RenderUnitJob, format: HDRCacheFormat?) {
        let unit = made.unit
        made.onProgress = { [weak self, weak made] value in
            DispatchQueue.main.async { [weak self, weak made] in
                guard let self, let made, self.job?.job === made, let current = self.current else { return }
                // Small steps only: every change redraws whatever shows it.
                if value - current.progress >= 0.02 || value >= 1 { self.current = (unit.range, value) }
            }
        }
        let task = Task(priority: .utility) { @MainActor [weak self] in
            let outcome: Error?
            do {
                try await made.run()
                outcome = nil
            } catch {
                outcome = error
            }
            self?.finished(made, error: outcome)
        }
        job = (unit, made, task, format)
        current = (unit.range, 0)
        refreshBar()
    }

    /// Check the layers actually shown, including transition handles and nested video.
    /// A reverse proxy in progress uses rough frames that must never become a permanent cache hit.
    static func sourcesReady(_ project: Project, range: TimeRange, library: MediaLibrary) -> Bool {
        func ready(_ layer: RenderSegment.Layer) -> Bool {
            let clip = layer.clip
            guard let item = project.mediaItem(clip.mediaID) else { return false }
            switch item.kind {
            case .video:
                guard let source = library.entry(item.id), source.video != nil, let revision = source.fileIdentity,
                      source.asset.url.standardizedFileURL == library.url(item).standardizedFileURL,
                      revision == MediaFileIdentity.readOnWorker(source.asset.url) else { return false }
                if clip.reversed, !clip.freeze, library.reversed.entry(item.id)?.video == nil { return false }
                return FileManager.default.isReadableFile(atPath: library.url(item).path)
            case .image:
                if !library.pictureRevisions.matches(library.url(item), named: item.fileName) {
                    return false
                }
                return FileManager.default.isReadableFile(atPath: library.url(item).path)
            case .sequence:
                return layer.nested?.allSatisfy(ready) == true
            default:
                return true
            }
        }
        guard let segment = RenderPlan.videoSegments(project).first(where: { $0.range.overlaps(range) }) else { return false }
        return !segment.layers.isEmpty && segment.layers.allSatisfy(ready)
    }

    private func finished(_ made: RenderUnitJob, error: Error?) {
        guard job?.job === made else { return }
        if let error, let format = job?.format, RenderUnitJob.missingEncoder(error) {
            unsupportedHDR(format)
        }
        let unit = made.unit
        job = nil
        current = nil
        requested.remove(unit.hash)
        if let error {
            if !(error is CancellationError) {
                renderCacheLog.error("Rendering a unit failed: \(String(describing: error), privacy: .public)")
                failed.insert(unit.hash)
            }
        } else {
            onDisk.insert(unit.hash)
            pendingOpen.prioritize(unit.hash)
            openPending()
            refreshBytes(prune: true)
        }
        refreshBar()
        tick()
    }

    private func cancelJob() {
        preparing = nil
        guard let job else { return }
        self.job = nil
        current = nil
        job.job.cancel()
        job.task.cancel()
        refreshBar()
    }

    private func refreshBar() {
        barNeedsRefresh = false
        let units = followedUnits
        let rendering: Set<String> = job.map { [$0.unit.hash] } ?? []
        let new = RenderCachePlan.bar(units, rendered: Set(files.keys), rendering: rendering)
        if new != bar { bar = new }
    }

    /// One worker pass for both byte counts and eviction ordering. A burst
    /// of completions retains at most one scan and a single pending request.
    private func refreshBytes(prune: Bool = false) {
        cleanup = nil
        guard sizeScan.begin(prune: prune) else { return }
        let store = self.store, keep = protectedFiles, otherFolders = lease.otherFolders
        let limit = prune ? Self.limitBytes : nil
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let report = RenderCacheBudget(folder: store.folder, files: RenderCacheStore.files(in: store.root),
                                           limit: limit, keep: keep, otherFolders: otherFolders)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let next = self.sizeScan.finish() {
                    self.refreshBytes(prune: next)
                    return
                }
                self.cleanup = report.candidates.isEmpty ? nil : report
                self.publishBytes(report)
            }
        }
    }

    /// File ownership can change between planning and commit. Recheck only
    /// a small batch while idle, after follow() has accepted the latest edit.
    private func trimBudget() {
        guard var report = cleanup, !BackgroundWork.shared.isPaused,
              activity.canPrefetch(at: ProcessInfo.processInfo.systemUptime, busy: false) else { return }
        guard report.limit == Self.limitBytes else { refreshBytes(prune: true); return }
        let otherFolders = lease.otherFolders
        for _ in 0..<min(8, report.candidates.count) {
            if let hash = report.removeNext(keep: protectedFiles, otherFolders: otherFolders) {
                onDisk.remove(hash)
                files[hash] = nil
                opening[hash] = nil
            }
        }
        cleanup = report.candidates.isEmpty ? nil : report
        publishBytes(report)
    }

    private func publishBytes(_ report: RenderCacheBudget) {
        if bytes != report.mine { bytes = report.mine }
        if totalBytes != report.total { totalBytes = report.total }
    }
}
