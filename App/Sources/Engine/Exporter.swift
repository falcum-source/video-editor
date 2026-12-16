import AVFoundation
import Combine
import EditorCore

/// Runs one export at a time (an `ExportJob`) and shows its progress. The jobs render with AVAssetReader and
/// AVAssetWriter (Export/ExportRenderer.swift); the settings are `ExportSettings` from the core.
final class Exporter: ObservableObject {
    /// The first export screen's two choices; kept for it. New screens use `ExportSettings`.
    enum Quality: String, CaseIterable, Identifiable {
        case h264, hevc

        var id: String { rawValue }

        var title: String {
            switch self {
            case .h264: return "H.264 (most compatible)"
            case .hevc: return "HEVC (smaller file)"
            }
        }

        var codec: ExportCodec { self == .h264 ? .h264 : .hevc }
    }

    enum Failure: Error { case busy, cannotStart, failed }

    /// The running job's progress, 0...1 (for screens that don't observe the job itself).
    @Published private(set) var progress: Double = 0
    @Published private(set) var isExporting: Bool = false
    /// The job going on, or the last one.
    @Published private(set) var job: ExportJob?

    @MainActor var lastStill: TemporaryExport?
    @MainActor var lastFrames: TemporaryExport?

    private var watching: Set<AnyCancellable> = []

    /// Takes a new job as the current one; false while another is running.
    @MainActor
    func begin(_ job: ExportJob) -> Bool {
        if let current = self.job, current.state.isRunning { return false }
        watching = []
        self.job = job
        progress = 0
        isExporting = true
        job.$progress.sink { [weak self] value in
            if self?.progress != value { self?.progress = value }
        }.store(in: &watching)
        job.$state.sink { [weak self] state in
            guard let self else { return }
            if self.isExporting != state.isRunning { self.isExporting = state.isRunning }
        }.store(in: &watching)
        return true
    }

    /// The first export screen's entry: the timeline at the project's size and frame rate to an .mp4 (replacing a
    /// file that is there). Throws `CancellationError` when cancelled.
    func export(_ built: BuiltTimeline, to url: URL, quality: Quality = .h264,
                temporary: TemporaryExport? = nil) async throws {
        let size = built.videoComposition.renderSize
        let frame = built.videoComposition.frameDuration
        let rate = frame.value > 0 && frame.timescale > 0
            ? FrameRate(Int64(frame.timescale), Int64(frame.value)) : .fps30
        let settings = ExportSettings(codec: quality.codec, resolution: .project, frameRate: .project,
                                      bitrate: .auto(.high), audio: .aac(.kbps256), fileType: .mp4)
        let bits = ExportSettings.videoBitsPerSecond(codec: settings.codec, bitrate: settings.bitrate,
                                                     width: Int(size.width), height: Int(size.height),
                                                     fps: rate.framesPerSecond)
        let resolved = ResolvedExport(codec: settings.codec, width: Int(size.width), height: Int(size.height),
                                      frameRate: rate, videoBitsPerSecond: bits,
                                      keyframeIntervalFrames: max(1, Int((2 * rate.framesPerSecond).rounded())),
                                      keyframeIntervalSeconds: 2, audio: settings.audio,
                                      range: TimeRange(start: .zero, duration: built.duration), fileType: .mp4,
                                      dynamicRange: Exporter.dynamicRange(of: built, codec: settings.codec))
        let job = try await MainActor.run { () throws -> ExportJob in
            let job = ExportJob(kind: .video)
            guard self.begin(job) else { throw Failure.busy }
            job.temporaryExport = temporary
            job.start {
                ExportJob.Prepared(request: ExportFormats.request(built, resolved, to: url),
                                   estimatedBytes: resolved.estimatedFileSize)
            }
            return job
        }
        try await withTaskCancellationHandler {
            _ = try await job.finished()
        } onCancel: {
            Task { @MainActor in job.cancel() }
        }
    }

    /// What a built timeline's frames are, for its file's tags: HDR only where the codec carries it.
    static func dynamicRange(of built: BuiltTimeline, codec: ExportCodec) -> ProjectDynamicRange {
        guard case .hdr(let transfer) = built.color, codec.supportsHDR else { return .sdr }
        return transfer == .pq ? .pq : .hlg
    }

    @MainActor
    func cancel() {
        job?.cancel()
    }
}
