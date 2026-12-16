import AVFoundation
import CoreImage
import EditorCore

/// Reads a video file's frames for analysis (stabilisation, tracking, faces, reframing): upright (the track's
/// orientation applied) and small, as BGRA buffers of its own, with each frame's media time. Runs on whatever
/// thread calls it; checks for cancellation of the calling task between frames.
final class FrameReader {
    enum Failure: LocalizedError {
        case noVideo, unreadable

        var errorDescription: String? {
            switch self {
            case .noVideo: return "The clip has no video to analyse."
            case .unreadable: return "Couldn't read the clip's video."
            }
        }
    }

    struct Frame {
        /// The media's own time.
        let time: Time
        let buffer: CVPixelBuffer
        var duration: Time = .zero
    }

    let asset: AVAsset
    let revision: MediaFileIdentity?
    let track: AVAssetTrack
    let orientation: CGImagePropertyOrientation
    /// The upright picture's size in the file.
    let uprightSize: CGSize
    /// The size frames are handed over at.
    let size: CGSize
    private let context: CIContext
    private var pool: CVPixelBufferPool?
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    /// `longSide`: the handed-over frames' longer side in pixels (never larger than the file's).
    init(asset: AVAsset, track: AVAssetTrack, naturalSize: CGSize, preferredTransform: CGAffineTransform,
         longSide: CGFloat, context: CIContext, revision: MediaFileIdentity? = nil) throws {
        guard naturalSize.width > 0, naturalSize.height > 0 else { throw Failure.noVideo }
        self.revision = revision
        self.asset = asset; self.track = track; self.context = context
        let turned = Compositor.orientation(preferredTransform)
        let sidewaysTurns: [CGImagePropertyOrientation] = [.left, .right, .leftMirrored, .rightMirrored]
        let upright = sidewaysTurns.contains(turned) ? CGSize(width: naturalSize.height, height: naturalSize.width) : naturalSize
        let shrink = min(1, longSide / max(upright.width, upright.height))
        orientation = turned
        uprightSize = upright
        // Even sides, as the video tools like them.
        size = CGSize(width: max(16, (upright.width * shrink / 2).rounded() * 2),
                      height: max(16, (upright.height * shrink / 2).rounded() * 2))
    }

    /// The upright picture's width over its height.
    var aspect: Double { Double(uprightSize.width / max(1, uprightSize.height)) }

    /// Every frame in a stretch of media time, in order. `each` returns false to stop early. With `every`, only a
    /// frame at least that long after the last one handed over (the others are decoded but not made small: for
    /// analyses that need a few frames a second of a long recording).
    func forEachFrame(in range: TimeRange, every: Time? = nil, includePreroll: Bool = false,
                      _ each: (Frame) throws -> Bool) throws {
        var lastHandedOver: Time?
        try samples(in: range) { frame in
            // A reader can include the frame held across the range start.
            guard includePreroll || frame.time + Time(seconds: 0.001) >= range.start, frame.time < range.end else { return true }
            if let every, let last = lastHandedOver, frame.time < last + every { return true }
            guard let small = upright(frame.buffer) else { return true }
            lastHandedOver = frame.time
            return try each(Frame(time: frame.time, buffer: small, duration: frame.duration))
        }
    }

    private func samples(in range: TimeRange, _ each: (Frame) throws -> Bool) throws {
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range.cm
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure.unreadable }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure.unreadable }
        defer { if reader.status == .reading { reader.cancelReading() } }
        while let sample = output.copyNextSampleBuffer() {
            // A hot device: wait (PerformanceMonitor.swift).
            BackgroundWork.shared.waitWhilePaused()
            try Task.checkCancellation()
            guard let source = CMSampleBufferGetImageBuffer(sample) else { continue }
            let time = Time(CMSampleBufferGetPresentationTimeStamp(sample))
            if try !each(Frame(time: time, buffer: source, duration: Time(CMSampleBufferGetDuration(sample)))) { return }
        }
        if reader.status == .failed { throw reader.error ?? Failure.unreadable }
    }

    /// Last presentation timestamp at or before the playhead. Include a held
    /// VFR sample even if its timestamp precedes this short decode window.
    /// Keep one upright buffer, including when picking the final frame.
    func trackingAnchor(_ window: TrackingWindow) throws -> Frame {
        let around = Time(seconds: 0.125)
        let range = TimeRange(start: max(.zero, window.picture - around), end: window.picture + around)
        var found: Frame?
        try samples(in: range) { frame in
            guard frame.time <= window.picture else { return false }
            found = frame
            return true
        }
        guard let found, let small = upright(found.buffer) else { throw Failure.unreadable }
        return Frame(time: found.time, buffer: small, duration: found.duration)
    }

    /// The frames of a stretch of media time from its end back to its start, read forwards a piece at a time
    /// (`piece` long) so only one piece is held at once.
    func forEachFrameBackwards(in range: TimeRange, piece: Time = Time(seconds: 1), _ each: (Frame) throws -> Bool) throws {
        var end = range.end
        while end > range.start {
            let start = max(range.start, end - piece)
            var frames: [Frame] = []
            try forEachFrame(in: TimeRange(start: start, end: end)) {
                if $0.time >= start { frames.append($0) }
                return true
            }
            for frame in frames.reversed() {
                try Task.checkCancellation()
                if try !each(frame) { return }
            }
            end = start
        }
    }

    /// A decoded frame turned upright and made small, in a buffer of our own.
    private func upright(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        let width = Int(size.width), height = Int(size.height)
        if pool == nil {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ]
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        let image = CIImage(cvPixelBuffer: source).oriented(orientation)
        let extent = image.extent
        let fitted = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
            .concatenating(CGAffineTransform(scaleX: CGFloat(width) / extent.width, y: CGFloat(height) / extent.height)),
                                       highQualityDownsample: true)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.render(fitted.cropped(to: bounds), to: buffer, bounds: bounds, colorSpace: colorSpace)
        return buffer
    }
}

extension FrameReader {
    /// A reader for a project's video item, from its opened file.
    static func make(for item: MediaItem, library: MediaLibrary, longSide: CGFloat, context: CIContext) throws -> FrameReader {
        guard item.kind == .video, let media = library.entry(item.id), let track = media.video else { throw Failure.noVideo }
        return try FrameReader(asset: media.asset, track: track, naturalSize: media.naturalSize,
                               preferredTransform: media.preferredTransform, longSide: longSide, context: context,
                               revision: media.fileIdentity)
    }
}
