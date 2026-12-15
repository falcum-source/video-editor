import AVFoundation
import EditorCore
import VideoToolbox

/// Renders one cache unit to its file: the timeline as export builds it (the original files, slow effects at their
/// best quality), its video composition at the cache's size, over the unit's stretch, picture only. Written by the
/// export renderer (AVAssetReaderVideoCompositionOutput into AVAssetWriter) as HEVC, or H.264 where the device
/// can't write HEVC, with a key frame every half second and no frame reordering so the preview seeks quickly.
final class RenderUnitJob: @unchecked Sendable {
    enum Failure: Error { case nothingToRender }

    let unit: RenderUnit
    private let renderer: ExportRenderer
    private let partial: URL
    private let final: URL
    private let publication = NSLock()
    private var cancelled = false

    /// `built`: the project built for export (`CompositionBuilder.build` with no resolver).
    init(unit: RenderUnit, built: BuiltTimeline, settings: RenderCacheSettings, frameRate: FrameRate, store: RenderCacheStore) throws {
        guard let composition = built.videoComposition.mutableCopy() as? AVMutableVideoComposition else {
            throw Failure.nothingToRender
        }
        composition.renderSize = CGSize(width: settings.width, height: settings.height)
        self.unit = unit
        // A cancelled writer can still be draining when the same unit is requested again.
        partial = store.partialURL(for: unit.hash + "-" + UUID().uuidString)
        final = store.url(for: unit.hash)
        try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
        renderer = ExportRenderer(ExportRequest(
            asset: built.composition, videoComposition: composition, audioMix: nil, timeRange: unit.range.cm,
            url: partial, fileType: .mov,
            videoSettings: RenderUnitJob.videoSettings(width: settings.width, height: settings.height, frameRate: frameRate,
                                                       color: built.color),
            audioSettings: nil, readerAudioSettings: nil,
            readerPixelFormat: RenderUnitJob.canWriteHEVC && RenderUnitJob.hdr(built.color) != nil ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                : kCVPixelFormatType_32BGRA))
    }

    /// Called on a background queue with 0…1.
    var onProgress: ((Double) -> Void)? {
        get { renderer.onProgress }
        set { renderer.onProgress = newValue }
    }

    /// Renders, then puts the file in its place. Throws `CancellationError` when cancelled (nothing is left).
    func run() async throws {
        defer { try? FileManager.default.removeItem(at: partial) }
        try await renderer.run()
        try publication.withLock {
            guard !cancelled, !Task.isCancelled else { throw CancellationError() }
            // Another writer may already have published this exact content.
            if !FileManager.default.fileExists(atPath: final.path) {
                try FileManager.default.moveItem(at: partial, to: final)
            }
        }
    }

    /// While paused no more frames are asked for (a drag, a heavy stretch playing, the app in the background).
    func setPaused(_ paused: Bool) { renderer.setPaused(paused) }
    func cancel() {
        publication.withLock { cancelled = true }
        renderer.cancel()
    }

    /// HEVC (H.264 where it can't be written) at about 0.15 bits per pixel per frame: the files are only ever played
    /// in the preview, at most its size. An HDR project's units are HEVC Main10 tagged as the project (BT.2020 HLG
    /// or PQ), so they play in the preview as the rest of it does.
    static func videoSettings(width: Int, height: Int, frameRate: FrameRate, hevc: Bool = RenderUnitJob.canWriteHEVC,
                              color: ColorPipeline = .sdr) -> [String: Any] {
        let fps = max(1, frameRate.framesPerSecond)
        let hdr = hevc ? RenderUnitJob.hdr(color) : nil
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: Double(width * height) * fps * 0.15,
            AVVideoMaxKeyFrameIntervalKey: max(1, Int((fps / 2).rounded())),
            AVVideoAllowFrameReorderingKey: false,
            AVVideoExpectedSourceFrameRateKey: fps,
        ]
        if hdr != nil { compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String }
        return [
            AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: ExportFormats.colorProperties(hdr ?? .sdr),
            AVVideoCompressionPropertiesKey: compression,
        ]
    }

    /// The HDR a pipeline writes, nil for SDR.
    static func hdr(_ color: ColorPipeline) -> ProjectDynamicRange? {
        guard case .hdr(let transfer) = color else { return nil }
        return transfer == .pq ? .pq : .hlg
    }

    /// Whether this device writes HEVC (asked once, of a throwaway writer).
    static let canWriteHEVC: Bool = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hevc-check-\(UUID().uuidString).mov")
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return false }
        let settings = videoSettings(width: 640, height: 360, frameRate: .fps30, hevc: true)
        return writer.canApply(outputSettings: settings, forMediaType: .video)
    }()
}
