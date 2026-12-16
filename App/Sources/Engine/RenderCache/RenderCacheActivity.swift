import Foundation

/// Monotonic time, shared by new render jobs, paused jobs and player cache adoption.
struct RenderCacheActivity {
    static let idleDelay: TimeInterval = 3
    private var quietSince: TimeInterval
    private var firstFile: TimeInterval?
    private var latestFile: TimeInterval?

    init(now: TimeInterval) { quietSince = now }

    /// Both playback edges, a paused seek or an edit restart the quiet period.
    mutating func interacted(at now: TimeInterval) { quietSince = now }

    func canRender(at now: TimeInterval, requested: Bool, automatic: Bool) -> Bool {
        requested || (automatic && now - quietSince >= Self.idleDelay)
    }

    mutating func filesChanged(at now: TimeInterval) {
        if firstFile == nil { firstFile = now }
        latestFile = now
    }

    mutating func filesApplied() {
        firstFile = nil
        latestFile = nil
    }

    /// Keep the current player item warm for a quick replay. Batch a burst of file opens,
    /// but a continuous stream of completions must not postpone adoption indefinitely.
    mutating func takeUpdate(at now: TimeInterval, busy: Bool) -> Bool {
        guard !busy, let firstFile, let latestFile,
              now - quietSince >= 0.75,
              now - latestFile >= 0.25 || now - firstFile >= 1.5 else { return false }
        filesApplied()
        return true
    }
}

/// Opening cached movies loads AV tracks and transforms. A running item
/// cannot use those files until playback stops, so let at most the in-flight
/// reads finish during playback, a fast scrub, or a quick replay.
extension RenderCacheActivity {
    func canPrefetch(at now: TimeInterval, busy: Bool) -> Bool {
        !busy && now - quietSince >= 0.25
    }
}
