import AVFoundation
import Combine
import EditorCore

/// Renders the timeline to a video file.
final class Exporter: ObservableObject {
    enum Quality: String, CaseIterable, Identifiable {
        case h264, hevc

        var id: String { rawValue }

        var title: String {
            switch self {
            case .h264: return "H.264 (most compatible)"
            case .hevc: return "HEVC (smaller file)"
            }
        }

        fileprivate var preset: String {
            switch self {
            case .h264: return AVAssetExportPresetHighestQuality
            case .hevc: return AVAssetExportPresetHEVCHighestQuality
            }
        }
    }

    enum Failure: Error { case busy, cannotStart, failed }

    @Published private(set) var progress: Double = 0      // 0...1
    @Published private(set) var isExporting: Bool = false

    // Both only touched on the main thread.
    private var session: AVAssetExportSession?
    private var timer: Timer?

    /// Renders the timeline to an .mp4 (replacing a file that is there). Throws `CancellationError` when cancelled.
    func export(_ built: BuiltTimeline, to url: URL, quality: Quality = .h264) async throws {
        // A copy, so an edit made while it renders can't change what is being rendered.
        let asset = built.composition.copy() as? AVAsset ?? built.composition
        guard let session = AVAssetExportSession(asset: asset, presetName: quality.preset) else {
            throw Failure.cannotStart
        }
        // The frame size is the video composition's render size (the project's), whatever the media's own sizes.
        session.videoComposition = built.videoComposition
        session.audioMix = built.audioMix
        session.outputURL = url
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true

        let started = await MainActor.run { self.begin(session) }
        guard started else { throw Failure.busy }
        // The export refuses to write over a file.
        try? FileManager.default.removeItem(at: url)

        await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                session.exportAsynchronously { done.resume() }
            }
        } onCancel: {
            session.cancelExport()
        }

        let status = session.status
        await MainActor.run { self.end(session, completed: status == .completed) }
        switch status {
        case .completed:
            return
        case .cancelled:
            try? FileManager.default.removeItem(at: url)
            throw CancellationError()
        default:
            try? FileManager.default.removeItem(at: url)
            throw session.error ?? Failure.failed
        }
    }

    func cancel() {
        session?.cancelExport()
    }

    /// False when an export is already running.
    private func begin(_ session: AVAssetExportSession) -> Bool {
        guard self.session == nil else { return false }
        self.session = session
        progress = 0
        isExporting = true
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self = self, let running = self.session else { return }
            // Never backwards, whatever the session reports.
            let now = min(1, max(self.progress, Double(running.progress)))
            if now != self.progress { self.progress = now }
        }
        // Common modes: the bar keeps moving while a finger is scrolling something.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        return true
    }

    private func end(_ session: AVAssetExportSession, completed: Bool) {
        guard self.session === session else { return }
        timer?.invalidate()
        timer = nil
        self.session = nil
        if completed { progress = 1 }
        isExporting = false
    }
}
