import Combine
import Foundation

/// What a clip analysis is doing (`model.analysis.kind`).
enum AnalysisKind: String {
    case stabilize, track, faces, reframe
    /// Scene edit detection (EditorModel+Scenes.swift); `clipID` is the clip's, or the media item's id when a
    /// media item is analysed on its own.
    case scenes

    var title: String {
        switch self {
        case .stabilize: return "Analysing for stabilisation"
        case .track: return "Tracking"
        case .faces: return "Finding faces"
        case .reframe: return "Finding the subject"
        case .scenes: return "Finding scene changes"
        }
    }
}

/// How far the clip analysis going on has got (stabilisation, tracking, faces, reframing; one at a time), for the
/// screens: observe `model.analysis`. Used from the main thread.
final class AnalysisProgress: ObservableObject {
    /// 0…1 while an analysis runs.
    @Published private(set) var fraction: Double = 0
    /// What is running; nil when nothing is.
    @Published private(set) var kind: AnalysisKind? = nil
    /// The clip being analysed.
    @Published private(set) var clipID: UUID? = nil

    var isRunning: Bool { kind != nil }

    /// Stops the job going on.
    private var stopJob: (() -> Void)?
    private(set) var isCancelled = false
    private var run = 0

    /// Starts a run; false when one is already going on.
    func begin(_ kind: AnalysisKind, clipID: UUID) -> Bool {
        guard self.kind == nil else { return false }
        run += 1
        isCancelled = false
        fraction = 0
        self.kind = kind
        self.clipID = clipID
        return true
    }

    /// The job's way to be stopped (it is stopped at once when the run was cancelled before it started).
    func attach(cancel: @escaping () -> Void) {
        stopJob = cancel
        if isCancelled { cancel() }
    }

    /// A reporter that can be called from any thread, as often as each frame: it only moves the bar forward, and
    /// only by a visible step.
    func reporter() -> (Double) -> Void {
        let run = self.run
        let lock = NSLock()
        var last = 0.0
        return { [weak self] value in
            let step: Bool = lock.withLock {
                guard value - last >= 0.005 || value >= 1 else { return false }
                last = value
                return true
            }
            guard step else { return }
            DispatchQueue.main.async {
                guard let self, self.kind != nil, self.run == run else { return }
                let next = min(1, max(self.fraction, value))
                if next != self.fraction { self.fraction = next }
            }
        }
    }

    func cancel() {
        guard kind != nil else { return }
        isCancelled = true
        stopJob?()
    }

    func end() {
        stopJob = nil
        kind = nil
        clipID = nil
        fraction = 0
    }
}
