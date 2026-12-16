import Combine
import EditorCore
import Foundation
import os
import UIKit

let performanceLog = Logger(subsystem: "com.destinovacall.editor", category: "performance")

extension CacheBudget {
    /// This device's budget for the in-memory caches (`CacheBudget.forDevice`).
    static let device = CacheBudget.forDevice(physicalMemory: ProcessInfo.processInfo.physicalMemory)
}

extension DeviceHeat {
    init(_ state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .serious
        }
    }
}

/// What the preview's automatic quality is doing and why, for a small indicator (`model.performance.state`).
struct PerformanceState: Equatable, Sendable {
    /// The quality setting is Automatic: `level` applies.
    var isAutomatic = true
    /// 0: the usual automatic size; each level above draws smaller (`scale`).
    var level = 0
    /// The size drawn against the usual automatic size (1, 0.75, 0.5, 0.375).
    var scale = 1.0
    /// Why the level last changed (`.none`: it hasn't).
    var reason: AdaptivePreviewPolicy.Reason = .none
    /// When it last changed.
    var changedAt: Date?
    var heat: DeviceHeat = .nominal
    var lowPowerMode = false
    /// Thumbnails, waveforms, analysis and the render cache are waiting for the device to cool down.
    var backgroundWorkPaused = false

    /// A short plain description for the indicator ("Smaller preview: device hot"); nil when nothing is lowered.
    var summary: String? {
        guard isAutomatic, level > 0 else { return backgroundWorkPaused ? "Device hot: background work paused" : nil }
        return "Preview at \(Int((scale * 100).rounded()))%: \(adjustmentReason)"
    }

    var adjustmentReason: String {
        if backgroundWorkPaused { return "device hot" }
        let why: String
        switch reason {
        case .droppedFrames, .slowFrames: why = "keeping playback smooth"
        case .heat: why = "device hot"
        case .lowPower: why = "Low Power Mode"
        case .memory: why = "memory low"
        case .recovered, .conditionsEased, .none: why = "keeping playback smooth"
        }
        return why
    }
}

/// Lets background work (thumbnails, waveforms, analysis) wait while the device is hot. Safe from any thread.
final class BackgroundWork: @unchecked Sendable {
    static let shared = BackgroundWork()

    private let lock = NSLock()
    private var paused = false
    private var waiting: [() -> Void] = []

    var isPaused: Bool { lock.withLock { paused } }

    func setPaused(_ on: Bool) {
        let resumed: [() -> Void] = lock.withLock {
            guard on != paused else { return [] }
            paused = on
            guard !on else { return [] }
            defer { waiting = [] }
            return waiting
        }
        resumed.forEach { $0() }
    }

    /// Runs `work` now, or once background work may go on again (on the thread that resumes it: call
    /// `DispatchQueue.async` inside if it matters).
    func whenAllowed(_ work: @escaping () -> Void) {
        let now: Bool = lock.withLock {
            guard paused else { return true }
            waiting.append(work)
            return false
        }
        if now { work() }
    }

    /// For work that runs in a loop on a thread of its own (reading a file's frames or sound): waits here while
    /// paused, looking every quarter of a second whether it may go on or was cancelled (`cancelled`).
    func waitWhilePaused(cancelled: () -> Bool = { Task.isCancelled }) {
        while isPaused, !cancelled() { Thread.sleep(forTimeInterval: 0.25) }
    }
}

/// Watches how smoothly the preview plays and the device's conditions (heat, Low Power Mode, memory warnings), and
/// acts on them (`AdaptivePreviewPolicy`): draws the Automatic preview smaller or larger, pauses background work
/// while the device is hot, and empties caches on a memory warning. One per open project. Used from the main thread.
final class PerformanceMonitor: ObservableObject {
    @Published private(set) var state = PerformanceState()
    /// The player's numbers of the last second while playing (as `model.playbackStats`), republished here so an
    /// overlay can observe them alone.
    @Published private(set) var stats = PlaybackStats()

    private var policy = AdaptivePreviewPolicy()
    private var observedStart: TimeInterval?
    private weak var player: PlayerEngine?
    private var watching: Set<AnyCancellable> = []
    private var memoryTimer: DispatchWorkItem?
    /// Empties the caches the project's model keeps (thumbnails, analysis sound, render cache bits).
    var onMemoryWarning: (() -> Void)?
    /// How long the last timeline build for the player took on the main thread, in milliseconds (not published:
    /// it changes with every edit).
    private(set) var lastBuildMilliseconds = 0.0
    /// The policy's last change time, and the same as a date for `state`.
    private var changedAt: (uptime: Double, date: Date)?

    private static var now: Double { ProcessInfo.processInfo.systemUptime }

    func attach(to player: PlayerEngine) {
        self.player = player
        player.$isPlaying.removeDuplicates().sink { [weak self] playing in
            // `$isPlaying` sends before the value changes: act once it has.
            DispatchQueue.main.async { self?.playingChanged(playing) }
        }.store(in: &watching)
        player.$stats.dropFirst().sink { [weak self, weak player] stats in
            guard let start = player?.measurementStartedAt else { return }
            DispatchQueue.main.async { self?.took(stats, startedAt: start) }
        }.store(in: &watching)
        let center = NotificationCenter.default
        center.publisher(for: ProcessInfo.thermalStateDidChangeNotification).sink { [weak self] _ in
            DispatchQueue.main.async { self?.conditionsChanged() }
        }.store(in: &watching)
        center.publisher(for: Notification.Name.NSProcessInfoPowerStateDidChange).sink { [weak self] _ in
            DispatchQueue.main.async { self?.conditionsChanged() }
        }.store(in: &watching)
        Self.pressure.$latest.compactMap { $0 }.sink { [weak self] warning in
            self?.memoryWarning(at: warning)
        }.store(in: &watching)
        conditionsChanged()
    }

    /// The quality setting changed: the indicator says whether the automatic level applies.
    func qualityChanged() { publish() }

    /// How long a timeline build for the player took (main thread), for the indicator and the log.
    func built(seconds: Double) {
        let ms = seconds * 1000
        if ms > 8 { performanceLog.debug("Timeline build took \(ms, format: .fixed(precision: 1)) ms") }
        lastBuildMilliseconds = ms
    }

    private func playingChanged(_ playing: Bool) {
        guard let player else { return }
        if playing, player.currentShuttleRate == 1 {
            policy.playbackStarted(at: Self.now)
        } else {
            policy.playbackStopped()
        }
    }

    private func took(_ new: PlaybackStats, startedAt start: TimeInterval) {
        guard let player, player.isPlaying, player.measurementStartedAt == start else { return }
        if new != stats { stats = new }
        // Only at normal speed: the shuttle's 2–8× skips frames on purpose.
        guard player.currentShuttleRate == 1 else {
            policy.playbackStopped()
            return
        }
        // Seek, speed changes and compositor replacement can start a new run
        // without pausing. Give each the same decoder settling interval.
        if observedStart != start {
            observedStart = start
            policy.playbackStarted(at: start)
        }
        let sample = PlaybackSample(framesPerSecond: new.framesPerSecond, targetFramesPerSecond: new.targetFramesPerSecond,
                                    averageRenderMilliseconds: new.averageRenderMilliseconds,
                                    slowestRenderMilliseconds: new.slowestRenderMilliseconds,
                                    droppedFrames: new.droppedFrames, framesDrawn: new.framesDrawn)
        if policy.observe(sample, at: Self.now) { apply() }
    }

    private func conditionsChanged() {
        let info = ProcessInfo.processInfo
        if policy.setConditions(heat: DeviceHeat(info.thermalState), lowPower: info.isLowPowerModeEnabled, at: Self.now) {
            apply()
        } else {
            publish()
        }
        BackgroundWork.shared.setPaused(policy.pausesBackgroundWork)
    }

    private static let pressure = PreviewPressure(
        NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .map { _ in PerformanceMonitor.now }
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    ) {
        performanceLog.info("Memory warning: emptying caches")
        // Once per warning regardless of the number of open windows.
        RenderCachePlan.discardCachedHashes()
        StillCache.shared.clear()
        AnimatedFrameCache.shared.clear()
        TitleRenderer.shared.clear()
        GraphicRenderer.shared.clear()
        MaskCache.shared.removeAll()
    }

    private func memoryWarning(at warning: TimeInterval) {
        // Opening another window during an existing hold must neither
        // forget it nor start the entire hold over again.
        let remaining = warning + policy.settings.memoryHold - Self.now
        guard remaining > 0 else { return }
        onMemoryWarning?()
        if policy.memoryWarning(at: warning) { apply() }
        // Lets the hold run out even while nothing plays.
        memoryTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.policy.tick(at: Self.now) { self.apply() }
        }
        memoryTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining + 0.1, execute: work)
    }

    private func apply() {
        guard let player else { return }
        let scale = CGFloat(policy.scale)
        if player.adaptiveScale != scale {
            performanceLog.info("Automatic preview at \(Double(scale), format: .fixed(precision: 3)) (\(self.policy.reason.rawValue, privacy: .public))")
            player.adaptiveScale = scale
        }
        publish()
    }

    private func publish() {
        var new = state
        new.isAutomatic = player?.previewQuality == .auto
        new.level = policy.level
        new.scale = policy.scale
        new.reason = policy.reason
        if let at = policy.changedAt, changedAt?.uptime != at {
            changedAt = (at, Date(timeIntervalSinceNow: at - Self.now))
        }
        new.changedAt = changedAt?.date
        new.heat = policy.heat
        new.lowPowerMode = policy.lowPower
        new.backgroundWorkPaused = policy.pausesBackgroundWork
        if new != state { state = new }
    }
}

/// One subscription to UIKit per process. Published replays the timestamp
/// to new windows without running the shared purge for them again.
final class PreviewPressure {
    @Published private(set) var latest: TimeInterval?

    init(_ warnings: AnyPublisher<TimeInterval, Never>, purge: @escaping () -> Void) {
        warnings.handleEvents(receiveOutput: { _ in purge() })
            .map { Optional($0) }
            .assign(to: &$latest)
    }
}
