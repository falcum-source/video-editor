import CoreImage
import CoreVideo
import EditorCore
import Foundation
import Vision

/// The Remove background effect: Vision finds the people (or, from iOS 17, the main subjects) in each frame and
/// everything else is made see-through, blurred or filled with a colour.
///
/// What it costs (see docs/effects-and-keyframes.md, "Background removal"):
/// - Vision runs on every frame that isn't in the cache, on the compositor's queue: the picture is drawn small for it
///   (the graphics chip waits for that), then the mask is made on the Neural Engine or graphics chip. The preview
///   uses Vision's fast level on a picture at most 512 pixels long; export the accurate level at up to 1024. Fast is
///   a few milliseconds on recent iPhones; accurate can be tens of milliseconds a frame, so export is slower.
/// - Masks are kept per clip, picture and frame time, not on adjustment layers or compound clips, whose picture
///   other clips change (`MaskCache`, up to 150 frames within the buffer byte budget),
///   so scrubbing back over a stretch or a paused frame being redrawn costs nothing.
/// - Each frame is cut out on its own, so edges can flicker a little; the feather softens that.
enum BackgroundRemoval {
    static func apply(_ effect: Effect, to image: CIImage, _ c: EffectRenderer.Context) -> CIImage {
        let extent = image.extent
        func v(_ key: String) -> Double { effect.value(key, at: c.sourceTime) }
        guard let plan = SubjectMaskPlan(effect, at: c.sourceTime, scale: c.pixelScale,
                                         unchangedPhoto: c.unchangedPhoto) else { return image }
        let key = MaskCache.Key(picture: c.cacheKey, time: plan.pictureTime.flicks, anySubject: plan.anySubject,
                                accurate: c.finalQuality, width: Int(extent.width), height: Int(extent.height))
        let kept = c.cacheKey == 0 ? nil : MaskCache.shared.mask(key)
        guard var mask = kept ?? make(image, key: key, keep: c.cacheKey != 0) else { return image }
        // Mask pictures start at 0, 0 at their own size: onto the picture.
        let maskExtent = mask.extent
        guard maskExtent.width > 0, maskExtent.height > 0 else { return image }
        mask = mask.transformed(by: CGAffineTransform(scaleX: extent.width / maskExtent.width,
                                                      y: extent.height / maskExtent.height)
            .concatenating(CGAffineTransform(translationX: extent.minX, y: extent.minY)))
        let feather = CGFloat(v("feather")) * c.pixelScale
        if feather >= 0.3 {
            mask = mask.clampedToExtent().applyingGaussianBlur(sigma: Double(feather) / 2)
        }
        mask = mask.cropped(to: extent)

        let background: CIImage
        switch plan.background {
        case 1:
            background = image.clampedToExtent().applyingGaussianBlur(sigma: Double(plan.blur)).cropped(to: extent)
        case 2:
            background = CIImage(color: GamingEffectRenderer.hsb(v("hue"), v("saturation"), v("brightness"))).cropped(to: extent)
        default:
            // See-through: the tracks below show.
            background = CIImage(color: .clear).cropped(to: extent)
        }
        return image.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: background, kCIInputMaskImageKey: mask,
        ]).cropped(to: extent)
    }

    /// Runs Vision on the picture and keeps the mask. nil when Vision finds nothing usable (the picture is then
    /// left as it is).
    private static func make(_ image: CIImage, key: MaskCache.Key, keep: Bool) -> CIImage? {
        let extent = image.extent
        let longest = max(extent.width, extent.height)
        guard longest >= 8 else { return nil }
        // Smaller for Vision: it works on a picture of its own size anyway.
        let scale = min(1, (key.accurate ? 1024 : 512) / longest)
        let small = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
            .concatenating(CGAffineTransform(scaleX: scale, y: scale)), highQualityDownsample: true)
        let handler = VNImageRequestHandler(ciImage: small, options: [:])
        var mask: CVPixelBuffer?
        if key.anySubject, #available(iOS 17.0, *) {
            mask = subjectMask(handler)
        }
        if mask == nil { mask = personMask(handler, accurate: key.accurate) }
        guard let mask else { return nil }
        let bitmap = CIImage(cvPixelBuffer: mask)
        if keep {
            let bytes = max(CVPixelBufferGetDataSize(mask), CVPixelBufferGetBytesPerRow(mask) * CVPixelBufferGetHeight(mask))
            MaskCache.shared.keep(bitmap, for: key, bytes: bytes)
        }
        return bitmap
    }

    private static func personMask(_ handler: VNImageRequestHandler, accurate: Bool) -> CVPixelBuffer? {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = accurate ? .accurate : .fast
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        guard (try? handler.perform([request])) != nil, let buffer = request.results?.first?.pixelBuffer else { return nil }
        return buffer
    }

    /// Every foreground subject Vision finds (people, pets, objects), as one mask.
    @available(iOS 17.0, *)
    private static func subjectMask(_ handler: VNImageRequestHandler) -> CVPixelBuffer? {
        let request = VNGenerateForegroundInstanceMaskRequest()
        guard (try? handler.perform([request])) != nil, let observation = request.results?.first,
              let buffer = try? observation.generateMask(forInstances: observation.allInstances) else { return nil }
        return buffer
    }
}

/// Masks already made, so the same frame isn't sent to Vision twice. Safe from any thread.
final class MaskCache: @unchecked Sendable {
    struct Key: Hashable {
        /// The clip and what was drawn on its picture before this effect (`EffectRenderer.Context.cacheKey`).
        var picture: Int
        var time: Int64
        var anySubject: Bool
        var accurate: Bool
        var width: Int, height: Int
    }

    static let shared = MaskCache()
    /// About five seconds of 30 fps video; each mask is a small 8-bit picture.
    static let limit = 150

    private let lock = NSLock()
    private let byteLimit: Int
    private var used = 0
    private var masks: [Key: (image: CIImage, bytes: Int)] = [:]
    private var order: [Key] = []

    init(byteLimit: Int = min(48 << 20, max(16 << 20, CacheBudget.device.stills / 4))) {
        self.byteLimit = max(0, byteLimit)
    }

    /// The mask for a key; for the preview, an export's sharper mask of the same frame does too.
    func mask(_ key: Key) -> CIImage? {
        lock.withLock {
            if let found = masks[key] { return found.image }
            guard !key.accurate else { return nil }
            var sharper = key
            sharper.accurate = true
            return masks[sharper]?.image
        }
    }

    func keep(_ mask: CIImage, for key: Key, bytes: Int) {
        guard bytes > 0, bytes <= byteLimit else { return }
        lock.withLock {
            if let old = masks.updateValue((mask, bytes), forKey: key) { used -= old.bytes }
            else { order.append(key) }
            used += bytes
            while used > byteLimit || order.count > MaskCache.limit {
                used -= masks.removeValue(forKey: order.removeFirst())?.bytes ?? 0
            }
        }
    }

    func removeAll() {
        lock.withLock { masks = [:]; order = []; used = 0 }
    }
}
