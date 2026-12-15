import AVFoundation
import EditorCore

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

    /// `built`: the project built for export (`CompositionBuilder.build` with no resolver).
    init(unit: RenderUnit, built: BuiltTimeline, settings: RenderCacheSettings, frameRate: FrameRate, store: RenderCacheStore) throws {
        guard let composition = built.videoComposition.mutableCopy() as? AVMutableVideoComposition else {
            throw Failure.nothingToRender
        }
        composition.renderSize = CGSize(width: settings.width, height: settings.height)
        self.unit = unit
        partial = store.partialURL(for: unit.hash)
        final = store.url(for: unit.hash)
        try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
        renderer = ExportRenderer(ExportRequest(
            asset: built.composition, videoComposition: composition, audioMix: nil, timeRange: unit.range.cm,
            url: partial, fileType: .mov,
            videoSettings: RenderUnitJob.videoSettings(width: settings.width, height: settings.height, frameRate: frameRate),
            audioSettings: nil, readerAudioSettings: nil))
    }

    /// Called on a background queue with 0…1.
    var onProgress: ((Double) -> Void)? {
        get { renderer.onProgress }
        set { renderer.onProgress = newValue }
    }

    /// Renders, then puts the file in its place. Throws `CancellationError` when cancelled (nothing is left).
    func run() async throws {
        do {
            try await renderer.run()
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
        try? FileManager.default.removeItem(at: final)
        try FileManager.default.moveItem(at: partial, to: final)
    }

    /// While paused no more frames are asked for (a drag, a heavy stretch playing, the app in the background).
    func setPaused(_ paused: Bool) { renderer.setPaused(paused) }
    func cancel() { renderer.cancel() }

    /// HEVC (H.264 where it can't be written) at about 0.15 bits per pixel per frame: the files are only ever played
    /// in the preview, at most its size.
    static func videoSettings(width: Int, height: Int, frameRate: FrameRate, hevc: Bool = RenderUnitJob.canWriteHEVC) -> [String: Any] {
        let fps = max(1, frameRate.framesPerSecond)
        return [
            AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Double(width * height) * fps * 0.15,
                AVVideoMaxKeyFrameIntervalKey: max(1, Int((fps / 2).rounded())),
                AVVideoAllowFrameReorderingKey: false,
                AVVideoExpectedSourceFrameRateKey: fps,
            ] as [String: Any],
        ]
    }

    /// Whether this device writes HEVC (asked once, of a throwaway writer).
    static let canWriteHEVC: Bool = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hevc-check-\(UUID().uuidString).mov")
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return false }
        let settings = videoSettings(width: 640, height: 360, frameRate: .fps30, hevc: true)
        return writer.canApply(outputSettings: settings, forMediaType: .video)
    }()
}
