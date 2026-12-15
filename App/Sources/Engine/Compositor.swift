import AVFoundation
import CoreImage
import EditorCore
import ImageIO
import Metal
import UIKit

/// One picture drawn in a frame: a video track's current frame, a still picture or a title.
struct FrameLayer {
    enum Source {
        case track(CMPersistentTrackID, orientation: CGImagePropertyOrientation)
        case still(URL)
        case title(TitleContent)
    }
    var source: Source
    /// The clip as it is on the timeline: where it is, its settings and their keyframes, its colour and effects.
    /// Its start, sourceStart and speed turn a timeline time into the media's own (`clip.sourceTime(at:)`).
    var clip: Clip
    var transition: RenderSegment.LayerTransition? = nil
    /// The picture's width at one file pixel per frame pixel, in frame widths, for `FitMode.original` (0: unknown,
    /// drawn as `.fit`).
    var original: CGFloat = 0

    /// How much of the layer shows at a time: its (animated) opacity, faded in and out.
    func strength(at time: Time) -> Double {
        var a = clip.opacity(at: time)
        let range = clip.range, fadeIn = clip.fadeIn, fadeOut = clip.fadeOut
        if fadeIn > .zero, time < range.start + fadeIn {
            a *= min(max(Double((time - range.start).flicks) / Double(fadeIn.flicks), 0), 1)
        }
        if fadeOut > .zero, time > range.end - fadeOut {
            a *= min(max(Double((range.end - time).flicks) / Double(fadeOut.flicks), 0), 1)
        }
        return a
    }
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
    /// One frame of the project, for motion blur's shutter.
    let frame: Time

    init(timeRange: CMTimeRange, layers: [FrameLayer], frame: Time, filler: CMPersistentTrackID) {
        self.timeRange = timeRange
        self.layers = layers
        self.frame = frame
        var ids: [CMPersistentTrackID] = layers.compactMap { if case .track(let id, _) = $0.source { return id } else { return nil } }
        ids = Array(Set(ids)).sorted()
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
    /// Optical flow for motion blur. Only touched on `queue`.
    private let motion = MotionTracker()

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
            let time = Time(request.compositionTime)
            var image = CIImage(color: .black).cropped(to: frame)
            defer { self.motion.endFrame() }
            for layer in instruction.layers {
                // Effects can make a frame slow (optical flow): a seek in the meantime drops it sooner.
                if self.cancelCount != asked { request.finishCancelledRequest(); return }
                let clip = layer.clip
                var strength = layer.strength(at: time)
                // A dip shows the outgoing clip in its first half and the incoming one in its second.
                var dip: (CIColor, Double)?
                var wipe: CGRect?
                if let t = layer.transition {
                    let p = t.progress(at: time)
                    switch t.kind {
                    case .crossDissolve:
                        if t.role == .incoming { strength *= p }
                    case .dipToBlack, .dipToWhite:
                        if (t.role == .outgoing) != (p < 0.5) { continue }
                        dip = (t.kind == .dipToBlack ? .black : .white, 1 - abs(2 * p - 1))
                    case .wipeLeft:
                        if t.role == .incoming { wipe = CGRect(x: size.width * (1 - p), y: 0, width: size.width * p, height: size.height) }
                    case .wipeRight:
                        if t.role == .incoming { wipe = CGRect(x: 0, y: 0, width: size.width * p, height: size.height) }
                    }
                }
                guard strength > 0.001, var picture = self.picture(for: layer, request: request, fitting: size) else { continue }
                // Effects and their keyframes run on the media's own time.
                let sourceTime = clip.sourceTime(at: time)
                if clip.effects.contains(where: \.enabled) {
                    var context = EffectRenderer.Context(pixelScale: Compositor.pixelScale(picture.extent, in: size, clip.transform.fit,
                                                                                           original: layer.original),
                                                         sourceTime: sourceTime)
                    if case .track(let id, _) = layer.source,
                       let quality = EffectRenderer.flowQuality(clip.effects, at: sourceTime) {
                        context.motion = self.motion.field(for: picture, track: id, clip: clip, time: time,
                                                           frame: instruction.frame, quality: quality, context: self.context)
                    }
                    picture = EffectRenderer.apply(clip.effects, to: picture, context)
                }
                picture = Compositor.adjust(picture, clip.color)
                // Masks are in the clip's own picture, so they are cut before it is placed and move with it.
                if !clip.masks.isEmpty {
                    picture = MaskRenderer.apply(clip.masks, to: picture,
                                                 pixelScale: Compositor.pixelScale(picture.extent, in: size, clip.transform.fit,
                                                                                   original: layer.original),
                                                 sourceTime: sourceTime)
                }
                picture = MotionBlur.place(picture, in: size, clip: clip, at: time, frame: instruction.frame,
                                           shutter: EffectRenderer.shutterAngle(clip.effects, at: sourceTime),
                                           original: layer.original)
                if let dip, dip.1 > 0 {
                    let color = dip.0
                    let wash = CIImage(color: CIColor(red: color.red, green: color.green, blue: color.blue, alpha: CGFloat(dip.1)))
                        .cropped(to: picture.extent)
                    // A masked clip dips only where it shows, so what its masks cut away stays cut away.
                    picture = clip.masks.isEmpty ? wash.composited(over: picture)
                        : wash.applyingFilter("CISourceAtopCompositing", parameters: [kCIInputBackgroundImageKey: picture])
                }
                if let wipe { picture = picture.cropped(to: wipe) }
                if strength < 1 {
                    picture = picture.applyingFilter("CIColorMatrix", parameters: [
                        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(strength)),
                    ])
                }
                // Opacity, fades and dissolves are already in the picture's alpha, so they weaken the blend too.
                image = MaskRenderer.blend(picture, over: image, clip.blendMode)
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
        case .title(let content):
            return TitleRenderer.shared.image(content, size: size)
        }
    }

    /// A clip's colour correction. Nothing is done for the identity.
    static func adjust(_ picture: CIImage, _ c: ColorAdjustment) -> CIImage {
        var out = picture
        if c.exposure != 0 {
            out = out.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: c.exposure])
        }
        if c.contrast != 1 || c.saturation != 1 {
            out = out.applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: c.saturation, kCIInputContrastKey: c.contrast, kCIInputBrightnessKey: 0,
            ])
        }
        if c.temperature != 0 || c.tint != 0 {
            // The picture is taken as lit by a bluer light (warmer result) or a warmer one (cooler result).
            out = out.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 6500 + 3000 * CGFloat(c.temperature), y: 100 * CGFloat(c.tint)),
                "inputTargetNeutral": CIVector(x: 6500, y: 0),
            ])
        }
        return out.cropped(to: picture.extent)
    }

    /// Sizes a picture to the frame by the clip's fit mode, then applies the clip's own scale, turn and position.
    /// `original`: see `FrameLayer.original`.
    static func place(_ picture: CIImage, in size: CGSize, _ t: ClipTransform, original: CGFloat = 0) -> CIImage {
        let extent = picture.extent
        guard extent.width > 0, extent.height > 0 else { return picture }
        let base = baseScale(extent, in: size, t.fit, original: original)
        let smallest = min(base.width, base.height) * CGFloat(t.scale)
        return picture.transformed(by: placement(extent, in: size, t, original: original), highQualityDownsample: smallest < 0.5)
    }

    /// How much a picture with this extent is scaled across and up to be sized to the frame by a fit mode (the
    /// clip's own scale aside).
    static func baseScale(_ extent: CGRect, in size: CGSize, _ fit: FitMode, original: CGFloat) -> CGSize {
        guard extent.width > 0, extent.height > 0 else { return CGSize(width: 1, height: 1) }
        let across = size.width / extent.width, up = size.height / extent.height
        let inside = min(across, up)
        switch fit {
        case .fit: return CGSize(width: inside, height: inside)
        case .fill: return CGSize(width: max(across, up), height: max(across, up))
        case .stretch: return CGSize(width: across, height: up)
        case .original:
            guard original > 0, original.isFinite else { return CGSize(width: inside, height: inside) }
            let s = size.width * original / extent.width
            return CGSize(width: s, height: s)
        }
    }

    /// Where `place` puts a picture with this extent.
    static func placement(_ extent: CGRect, in size: CGSize, _ t: ClipTransform, original: CGFloat = 0) -> CGAffineTransform {
        let base = baseScale(extent, in: size, t.fit, original: original)
        var m = CGAffineTransform(translationX: -extent.midX, y: -extent.midY)
        // Stretched before it is turned: a stretched picture turns as the frame-shaped picture it now is.
        m = m.concatenating(CGAffineTransform(scaleX: base.width * CGFloat(t.scale), y: base.height * CGFloat(t.scale)))
        // Core Image's y axis points up; the editor's turns are clockwise and its y points down.
        m = m.concatenating(CGAffineTransform(rotationAngle: -CGFloat(t.rotation) * .pi / 180))
        m = m.concatenating(CGAffineTransform(translationX: size.width * (0.5 + CGFloat(t.x)), y: size.height * (0.5 - CGFloat(t.y))))
        return m
    }

    /// The picture's pixels per pixel of a 1080-high frame, where its fit mode puts it in the frame (the clip's
    /// own scale aside, so a blur grows with the clip when it is zoomed in, as if it were part of the picture).
    static func pixelScale(_ extent: CGRect, in size: CGSize, _ fit: FitMode = .fit, original: CGFloat = 0) -> CGFloat {
        guard extent.width > 0, extent.height > 0, size.height > 0 else { return 1 }
        let up = baseScale(extent, in: size, fit, original: original).height
        return up > 0 ? size.height / 1080 / up : 1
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

/// Titles drawn as pictures the size of the frame, kept while they are used.
final class TitleRenderer {
    static let shared = TitleRenderer()

    private final class Entry {
        let image: CIImage
        init(_ image: CIImage) { self.image = image }
    }
    private let images = NSCache<NSString, Entry>()

    init() { images.countLimit = 32 }

    func image(_ content: TitleContent, size: CGSize) -> CIImage? {
        guard size.width >= 1, size.height >= 1 else { return nil }
        let key = "\(content.hashValue)|\(Int(size.width))x\(Int(size.height))" as NSString
        if let made = images.object(forKey: key) { return made.image }
        guard let cg = TitleRenderer.draw(content, size: size) else { return nil }
        let image = CIImage(cgImage: cg)
        images.setObject(Entry(image), forKey: key)
        return image
    }

    static func draw(_ content: TitleContent, size: CGSize) -> CGImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let fontSize = max(4, size.height * CGFloat(content.size))
        let font = UIFont(name: content.fontName, size: fontSize) ?? .boldSystemFont(ofSize: fontSize)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = switch content.alignment {
        case .leading: .left
        case .center: .center
        case .trailing: .right
        }
        let text = NSAttributedString(string: content.text, attributes: [
            .font: font,
            .foregroundColor: UIColor(content.color),
            .paragraphStyle: paragraph,
        ])
        let margin = size.width * 0.06
        let room = CGSize(width: size.width - margin * 2, height: size.height - margin * 2)
        let needed = text.boundingRect(with: room, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        let box = CGRect(x: margin, y: (size.height - needed.height) / 2, width: room.width, height: needed.height)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            if content.background.alpha > 0 {
                // Behind the lines only, not the whole width.
                let width = min(room.width, needed.width)
                let x: CGFloat = switch content.alignment {
                case .leading: margin
                case .center: (size.width - width) / 2
                case .trailing: size.width - margin - width
                }
                let pad = fontSize * 0.3
                let back = CGRect(x: x - pad, y: box.minY - pad, width: width + pad * 2, height: box.height + pad * 2)
                UIColor(content.background).setFill()
                UIBezierPath(roundedRect: back, cornerRadius: pad).fill()
            }
            text.draw(with: box, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        }
        return image.cgImage
    }
}

extension UIColor {
    convenience init(_ c: RGBA) {
        self.init(red: CGFloat(c.red), green: CGFloat(c.green), blue: CGFloat(c.blue), alpha: CGFloat(c.alpha))
    }
}
