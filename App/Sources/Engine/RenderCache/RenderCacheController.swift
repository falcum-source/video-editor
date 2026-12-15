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
    /// Seconds with no edit and no playing before `whenIdle` starts.
    static let idleDelay: TimeInterval = 3
    /// Changing this throws every file away: raise it whenever the compositor draws differently.
    static let rendererVersion = "r1"

    private weak var model: EditorModel?
    private let store: RenderCacheStore
    private var onDisk: Set<String> = []
    private var files: [String: RenderedFile] = [:]
    private var opening: Set<String> = []
    /// Units that couldn't be rendered this time the project is open: not tried again until it is reopened.
    private var failed: Set<String> = []
    /// Asked for by `renderInToOut` / `renderAll`.
    private var requested: Set<String> = []
    private var job: (unit: RenderUnit, job: RenderUnitJob, task: Task<Void, Never>)?
    /// The units last worked out (for the builds and for `followed`).
    private var plan: (project: Project, settings: RenderCacheSettings, units: [RenderUnit])?
    /// The project and settings `tick` last took in.
    private var followed: (project: Project, settings: RenderCacheSettings)?
    /// The last placements a build made, pinned during a drag (`RenderedUnits.pinned`).
    private var placements: [RenderPlacement] = []
    private var lastChange = ProcessInfo.processInfo.systemUptime
    private var playerNeedsFiles = false
    private var inBackground = false
    private var timer: Timer?
    private var watching: Set<AnyCancellable> = []

    init(model: EditorModel, root: URL = RenderCacheStore.sharedRoot) {
        self.model = model
        store = RenderCacheStore(projectID: model.rootProject.id, root: root)
        onDisk = store.hashesOnDisk()
        refreshBytes()
        model.player.$isPlaying.removeDuplicates().sink { [weak self] playing in
            if playing { self?.lastChange = ProcessInfo.processInfo.systemUptime }
            DispatchQueue.main.async { self?.tick() }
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
        var units = RenderedUnits(settings: settings, files: files,
                                  plan: { [weak self] project, hashing in
                                      self?.units(project, settings: settings, hashing: hashing)
                                          ?? RenderCachePlan.units(project, settings: settings, hashing: hashing)
                                  })
        if model.isDragging {
            units.pinned = placements
        } else {
            units.placed = { [weak self] placed in self?.placements = placed }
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
        return RenderCacheSettings(width: size.width, height: size.height,
                                   salt: "\(RenderCacheController.rendererVersion)-\(build)")
    }

    /// The units of a project, kept for the last one asked (every build and the bar ask for the same).
    private func units(_ project: Project, settings: RenderCacheSettings, hashing: ((TimeRange) -> Bool)? = nil) -> [RenderUnit] {
        if let plan, plan.settings == settings, plan.project == project { return plan.units }
        // A few stretches only (a drag): not kept, it changes again in a moment.
        if let hashing { return RenderCachePlan.units(project, settings: settings, hashing: hashing) }
        let units = RenderCachePlan.units(project, settings: settings)
        plan = (project, settings, units)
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
        requested = []
        cancelJob()
        tick()
    }

    /// Deletes this project's files; the preview draws everything live again.
    func deleteFiles() {
        requested = []
        cancelJob()
        store.deleteAll()
        onDisk = []
        files = [:]
        failed = []
        placements = []
        followed = nil
        refreshBytes()
        refreshBar()
        model?.rebuildPlayer()
    }

    private func request(_ units: [RenderUnit]) {
        for unit in units { failed.remove(unit.hash); requested.insert(unit.hash) }
        tick()
    }

    // MARK: Running

    /// Looks at what changed (the project, the preview's quality, playing, dragging, exporting) and starts,
    /// pauses or stops rendering. Twice a second, and on each of those changes.
    func tick() {
        guard let model, model.isOpen else { return }
        let dragging = model.isDragging
        if !dragging { follow(model.project) }
        guard let followed else { return }
        let units = self.units(followed.project, settings: followed.settings)

        // A file finished or opened while playing or dragging: the player gets it once that's over.
        if playerNeedsFiles, !dragging, !model.player.isPlaying {
            playerNeedsFiles = false
            model.rebuildPlayer()
        }

        let exporting = model.exporter.isExporting
        if exporting, job != nil { cancelJob() }
        let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        let pause = dragging || exporting || inBackground || hot || playingSomethingHeavy(units)
        let candidates = queue(units)
        if waiting != candidates.count { waiting = candidates.count }
        if let job {
            job.job.setPaused(pause)
            return
        }
        guard !pause, let next = candidates.first else { return }
        start(next, project: followed.project, settings: followed.settings)
    }

    private func queue(_ units: [RenderUnit]) -> [RenderUnit] {
        guard let model else { return [] }
        let now = ProcessInfo.processInfo.systemUptime
        let idle = auto == .whenIdle && !ProcessInfo.processInfo.isLowPowerModeEnabled && !model.player.isPlaying
            && now - lastChange >= RenderCacheController.idleDelay
        return RenderCachePlan.queue(units, playhead: model.player.time, rendered: onDisk.union(failed), all: !requested.isEmpty)
            .filter { requested.contains($0.hash) || (idle && $0.needsRender) }
    }

    /// Playing a stretch that the preview draws live and that is heavier than one plain clip.
    private func playingSomethingHeavy(_ units: [RenderUnit]) -> Bool {
        guard let model, model.player.isPlaying else { return false }
        let time = model.player.time
        guard let unit = units.first(where: { $0.range.contains(time) }) else { return false }
        return files[unit.hash] == nil && unit.cost > 1
    }

    /// Takes in a new project (or preview quality): new units, files to open, a job that is no longer wanted.
    private func follow(_ project: Project) {
        let settings = self.settings(for: project)
        if let followed, followed.settings == settings, followed.project == project { return }
        followed = (project, settings)
        lastChange = ProcessInfo.processInfo.systemUptime
        let units = self.units(project, settings: settings)
        let hashes = Set(units.map(\.hash))
        if let job, !hashes.contains(job.unit.hash) { cancelJob() }
        // Files made earlier (another session, or before an undo) that this timeline uses again.
        for hash in hashes where onDisk.contains(hash) && files[hash] == nil && !opening.contains(hash) {
            open(hash)
        }
        refreshBar()
    }

    private func open(_ hash: String) {
        opening.insert(hash)
        let store = self.store
        Task { [weak self] in
            let file = await store.open(hash)
            await MainActor.run {
                guard let self else { return }
                self.opening.remove(hash)
                if let file {
                    self.files[hash] = file
                    store.markUsed([hash])
                    self.playerNeedsFiles = true
                } else {
                    self.onDisk.remove(hash)
                }
                self.refreshBar()
                self.tick()
            }
        }
    }

    private func start(_ unit: RenderUnit, project: Project, settings: RenderCacheSettings) {
        guard let model, let built = CompositionBuilder.build(project, library: model.library, filler: model.filler) else {
            failed.insert(unit.hash)
            return
        }
        let made: RenderUnitJob
        do {
            made = try RenderUnitJob(unit: unit, built: built, settings: settings, frameRate: project.settings.frameRate, store: store)
        } catch {
            failed.insert(unit.hash)
            return
        }
        made.onProgress = { [weak self] value in
            DispatchQueue.main.async {
                guard let self, let current = self.current, current.range == unit.range else { return }
                // Small steps only: every change redraws whatever shows it.
                if value - current.progress >= 0.02 || value >= 1 { self.current = (unit.range, value) }
            }
        }
        let task = Task(priority: .utility) { [weak self] in
            let outcome: Error?
            do {
                try await made.run()
                outcome = nil
            } catch {
                outcome = error
            }
            await MainActor.run { self?.finished(unit, error: outcome) }
        }
        job = (unit, made, task)
        current = (unit.range, 0)
        refreshBar()
    }

    private func finished(_ unit: RenderUnit, error: Error?) {
        guard job?.unit.hash == unit.hash else { return }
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
            open(unit.hash)
            let keep = Set(followedUnits.map(\.hash))
            let gone = store.evict(limit: RenderCacheController.limitBytes, keep: keep)
            for hash in gone { onDisk.remove(hash); files[hash] = nil }
            if !gone.isEmpty { playerNeedsFiles = true }
            refreshBytes()
        }
        refreshBar()
        tick()
    }

    private func cancelJob() {
        guard let job else { return }
        self.job = nil
        current = nil
        job.job.cancel()
        job.task.cancel()
        refreshBar()
    }

    private var followedUnits: [RenderUnit] {
        followed.map { units($0.project, settings: $0.settings) } ?? []
    }

    private func refreshBar() {
        let units = followedUnits
        let rendering: Set<String> = job.map { [$0.unit.hash] } ?? []
        let new = RenderCachePlan.bar(units, rendered: Set(files.keys), rendering: rendering)
        if new != bar { bar = new }
    }

    private func refreshBytes() {
        let store = self.store
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let mine = store.bytes, all = store.totalBytes
            DispatchQueue.main.async {
                guard let self else { return }
                if self.bytes != mine { self.bytes = mine }
                if self.totalBytes != all { self.totalBytes = all }
            }
        }
    }
}
