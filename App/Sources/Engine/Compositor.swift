import AVFoundation
import CoreImage
import EditorCore
import ImageIO
import Metal

/// One picture drawn in a frame: a video track's current frame or a still picture.
struct FrameLayer {
    enum Source {
        case track(CMPersistentTrackID, orientation: CGImagePropertyOrientation)
        case still(URL)
    }
    var source: Source
    var transform: ClipTransform
    var opacity: Double
}

/// What the compositor draws during one stretch of the timeline (one render segment).
final class FrameInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = false
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    /// Lowest first.
    let layers: [FrameLayer]

    init(timeRange: CMTimeRange, layers: [FrameLayer], filler: CMPersistentTrackID) {
        self.timeRange = timeRange
        self.layers = layers
        var ids: [CMPersistentTrackID] = layers.compactMap { if case .track(let id, _) = $0.source { return id } else { return nil } }
        // A frame with no video in it (a gap, or only pictures) still needs a track to be drawn at all.
        if ids.isEmpty, filler != kCMPersistentTrackID_Invalid { ids = [filler] }
        // Without the filler: nil ("every track"), never track 0, which no composition has.
        requiredSourceTrackIDs = ids.isEmpty ? nil : ids.map { NSNumber(value: $0) }
    }
}

/// Draws every frame of the preview and the export: the layers of the frame's instruction, lowest first, on the
/// graphics chip (Core Image on Metal).
final class Compositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    // `any Sendable` values: that is how the iOS 18 and later SDKs declare these two.
    let sourcePixelBufferAttributes: [String: any Sendable]? = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]

    private static let onQueue = DispatchSpecificKey<Bool>()
    private let queue: DispatchQueue = {
        let queue = DispatchQueue(label: "editor.compositor", qos: .userInteractive)
        // So a call made on the queue itself can tell (see cancelAllPendingVideoCompositionRequests).
        queue.setSpecific(key: Compositor.onQueue, value: true)
        return queue
    }()
    private let context: CIContext = {
        let options: [CIContextOption: Any] = [.cacheIntermediates: false]
        if let device = MTLCreateSystemDefaultDevice() { return CIContext(mtlDevice: device, options: options) }
        return CIContext(options: options)
    }()
    private let colorSpace = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()
    /// Requests asked for before this many cancels are dropped. Read and written under `lock` (cancels come from
    /// another thread than the drawing queue).
    private var cancels = 0
    private let lock = NSLock()

    private var cancelCount: Int {
        lock.lock(); defer { lock.unlock() }
        return cancels
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        let asked = cancelCount
        queue.async {
            if self.cancelCount != asked { request.finishCancelledRequest(); return }
            guard let instruction = request.videoCompositionInstruction as? FrameInstruction,
                  let output = request.renderContext.newPixelBuffer() else {
                request.finish(with: NSError(domain: "Editor.Compositor", code: 1))
                return
            }
            let size = request.renderContext.size
            let frame = CGRect(origin: .zero, size: size)
            var image = CIImage(color: .black).cropped(to: frame)
            for layer in instruction.layers where layer.opacity > 0 {
                guard var picture = self.picture(for: layer, request: request, fitting: size) else { continue }
                picture = Compositor.place(picture, in: size, layer.transform)
                if layer.opacity < 1 {
                    picture = picture.applyingFilter("CIColorMatrix", parameters: [
                        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(layer.opacity)),
                    ])
                }
                image = picture.composited(over: image)
            }
            self.context.render(image.cropped(to: frame), to: output, bounds: frame, colorSpace: self.colorSpace)
            request.finish(withComposedVideoFrame: output)
        }
    }

    func cancelAllPendingVideoCompositionRequests() {
        lock.lock(); cancels += 1; lock.unlock()
        // AVFoundation asks for this to return only once every pending request is answered. They all are once
        // the queue has run what is on it: each one sees the new count and cancels. Not from the queue itself,
        // which would wait for itself.
        if DispatchQueue.getSpecific(key: Compositor.onQueue) == nil { queue.sync {} }
    }

    private func picture(for layer: FrameLayer, request: AVAsynchronousVideoCompositionRequest, fitting size: CGSize) -> CIImage? {
        switch layer.source {
        case .track(let id, let orientation):
            guard let buffer = request.sourceFrame(byTrackID: id) else { return nil }
            return CIImage(cvPixelBuffer: buffer).oriented(orientation)
        case .still(let url):
            return StillCache.shared.image(url, maxSide: max(size.width, size.height) * 2)
        }
    }

    /// Fits a picture inside the frame, then applies the clip's own scale, turn and position.
    static func place(_ picture: CIImage, in size: CGSize, _ t: ClipTransform) -> CIImage {
        let extent = picture.extent
        guard extent.width > 0, extent.height > 0 else { return picture }
        let fit = min(size.width / extent.width, size.height / extent.height) * CGFloat(t.scale)
        var m = CGAffineTransform(translationX: -extent.midX, y: -extent.midY)
        m = m.concatenating(CGAffineTransform(scaleX: fit, y: fit))
        // Core Image's y axis points up; the editor's turns are clockwise and its y points down.
        m = m.concatenating(CGAffineTransform(rotationAngle: -CGFloat(t.rotation) * .pi / 180))
        m = m.concatenating(CGAffineTransform(translationX: size.width * (0.5 + CGFloat(t.x)), y: size.height * (0.5 - CGFloat(t.y))))
        return picture.transformed(by: m, highQualityDownsample: fit < 0.5)
    }

    /// Which way up a video track's frames are, from its preferred transform (iPhone videos are stored sideways).
    static func orientation(_ t: CGAffineTransform) -> CGImagePropertyOrientation {
        switch (t.a.rounded(), t.b.rounded(), t.c.rounded(), t.d.rounded()) {
        case (0, 1, -1, 0): return .right
        case (0, -1, 1, 0): return .left
        case (-1, 0, 0, -1): return .down
        case (-1, 0, 0, 1): return .upMirrored
        case (1, 0, 0, -1): return .downMirrored
        // A quarter turn and mirrored (the front camera in portrait with mirroring on).
        case (0, 1, 1, 0): return .leftMirrored
        case (0, -1, -1, 0): return .rightMirrored
        default: return .up
        }
    }
}

/// Still pictures decoded once, no larger than needed. Only as many as fit in an eighth of the device's memory are
/// kept (a 12-megapixel photo is about 45 MB decoded); one that was dropped is decoded again when it comes back.
final class StillCache {
    static let shared = StillCache()

    private final class Entry {
        let image: CIImage
        /// The longest side it was decoded at.
        let side: Int
        init(image: CIImage, side: Int) { self.image = image; self.side = side }
    }

    // NSCache is safe from several threads and empties itself when the system runs short of memory.
    private let images = NSCache<NSURL, Entry>()

    init() {
        images.totalCostLimit = Int(min(ProcessInfo.processInfo.physicalMemory / 8, 1 << 30))
    }

    func image(_ url: URL, maxSide: CGFloat) -> CIImage? {
        let side = max(256, Int(maxSide))
        // Decoded at least this large already: reused (a larger project asks for a larger decode).
        if let entry = images.object(forKey: url as NSURL), entry.side >= side { return entry.image }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
            // Decoded now, on the compositor's queue, not later in the middle of drawing.
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let image = CIImage(cgImage: cg)
        images.setObject(Entry(image: image, side: side), forKey: url as NSURL, cost: cg.bytesPerRow * cg.height)
        return image
    }

    func clear() { images.removeAllObjects() }
}
