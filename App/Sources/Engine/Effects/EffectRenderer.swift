import CoreImage
import EditorCore
import Foundation
import os

/// Where the effects say what went wrong (a kernel that didn't load): nothing on screen does.
let effectsLog = Logger(subsystem: "Destinova", category: "effects")

/// Draws a clip's effects onto its picture, in the clip's order, before the picture is placed in the frame. Safe
/// from any thread: it keeps no state of its own beyond the kernels, which are loaded once.
enum EffectRenderer {
    struct Context {
        /// The picture's pixels per pixel of a 1080-high frame: pixel sizes in effects are given at 1080.
        var pixelScale: CGFloat
        /// Where in the clip's media the frame is: effect values are keyframed in source time.
        var sourceTime: Time
        /// How the picture's content moves over one frame, when known (for motion blur).
        var motion: MotionField? = nil
        /// Drawing for export (or another final picture) rather than the preview: Remove background uses Vision's
        /// accurate level then.
        var finalQuality: Bool = false
        /// Tells pictures apart for kept work (`MaskCache`): the clip and what was drawn on it before the effect
        /// being drawn. 0 disables reuse for this picture.
        var cacheKey: Int = 0
        var maskInputs: SubjectMaskInputs? = nil
        /// Valid only before the first enabled effect.
        var unchangedPhoto = false
    }

    static func apply(_ effects: [Effect], to image: CIImage, _ context: Context) -> CIImage {
        var out = image
        var context = context
        let picture = context.cacheKey
        for (index, effect) in effects.enumerated() where effect.enabled {
            if effect.kind == .removeBackground {
                context.cacheKey = context.maskInputs?.key(at: index, picture: picture, pixelScale: context.pixelScale,
                                                           motionScale: context.motion?.scale) ?? 0
            }
            out = apply(effect, to: out, context)
            // Even a fixed slider can animate pixels (film grain, shake…).
            context.unchangedPhoto = false
        }
        return out
    }

    /// The first switched-on motion blur's shutter angle (degrees) at a source time; 0 for none.
    static func shutterAngle(_ effects: [Effect], at sourceTime: Time) -> Double {
        guard let blur = effects.first(where: { $0.enabled && $0.kind == .motionBlur }) else { return 0 }
        return blur.value("shutterAngle", at: sourceTime)
    }

    /// Whether the clip's motion blur may measure movement in its picture somewhere (quality 2 or 3, keyframes
    /// included): such a clip gets a track that plays it a frame behind (`TimeRemapRenderer.previousFrameTrack`).
    static func measuresFlow(_ effects: [Effect]) -> Bool {
        guard let blur = effects.first(where: { $0.enabled && $0.kind == .motionBlur }) else { return false }
        guard let quality = blur.parameters["quality"] else { return true }   // the default, 2
        return quality.value.rounded() >= 2 || quality.keyframes.contains { $0.value.rounded() >= 2 }
    }

    /// The optical-flow quality the clip's motion blur wants (2 or 3), or nil when it blurs only the clip's own
    /// movement (quality 1) or there is none.
    static func flowQuality(_ effects: [Effect], at sourceTime: Time) -> Int? {
        guard let blur = effects.first(where: { $0.enabled && $0.kind == .motionBlur }),
              blur.value("shutterAngle", at: sourceTime) > 0 else { return nil }
        let quality = Int(blur.value("quality", at: sourceTime).rounded())
        return quality >= 2 ? min(quality, 3) : nil
    }

    private static func apply(_ effect: Effect, to image: CIImage, _ c: Context) -> CIImage {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0, !extent.isInfinite else { return image }
        func v(_ key: String) -> Double { effect.value(key, at: c.sourceTime) }
        func px(_ key: String) -> CGFloat { CGFloat(v(key)) * c.pixelScale }

        switch effect.kind {
        case .motionBlur:
            // The clip's own movement is blurred where it is placed (MotionBlur.place); here only its content.
            guard let field = c.motion else { return image }
            let quality = Int(v("quality").rounded())
            return flowBlur(image, field, shutter: v("shutterAngle"), maxTaps: quality >= 3 ? 32 : 16)

        case .gaussianBlur:
            let r = px("radius")
            guard r >= 0.3 else { return image }
            // Clamped first so the edges don't fade to clear.
            return image.clampedToExtent().applyingGaussianBlur(sigma: Double(r)).cropped(to: extent)

        case .directionalBlur:
            let r = px("radius")
            guard r >= 0.5 else { return image }
            // The editor's angles turn clockwise; Core Image's y points up.
            return image.clampedToExtent().applyingFilter("CIMotionBlur", parameters: [
                kCIInputRadiusKey: r,
                kCIInputAngleKey: -v("angle") * .pi / 180,
            ]).cropped(to: extent)

        case .sharpen:
            let amount = v("amount")
            guard amount > 0.001 else { return image }
            return image.clampedToExtent().applyingFilter("CIUnsharpMask", parameters: [
                kCIInputRadiusKey: max(0.5, 2.5 * c.pixelScale),
                kCIInputIntensityKey: amount,
            ]).cropped(to: extent)

        case .vignette:
            let intensity = v("intensity")
            guard intensity > 0.001 else { return image }
            return image.applyingFilter("CIVignette", parameters: [
                kCIInputIntensityKey: intensity,
                kCIInputRadiusKey: v("radius"),
            ]).cropped(to: extent)

        case .glow:
            let intensity = v("intensity"), r = px("radius")
            guard intensity > 0.001, r >= 0.5 else { return image }
            return image.clampedToExtent().applyingFilter("CIBloom", parameters: [
                kCIInputRadiusKey: r,
                kCIInputIntensityKey: intensity,
            ]).cropped(to: extent)

        case .radiantGlow:
            return RadiantGlowRenderer.draw(effect, on: image, at: c.sourceTime, pixelScale: c.pixelScale)

        case .chromaKey:
            guard let kernel = chromaKernel else { return image }
            return kernel.apply(extent: extent, arguments: [
                image, v("hue") / 360, v("tolerance"), v("softness"), v("spill"),
            ]) ?? image

        case .filmGrain:
            let amount = v("amount")
            guard amount > 0.001 else { return image }
            return grain(image, amount: amount, size: CGFloat(v("size")) * c.pixelScale, seed: c.sourceTime)

        case .pixelate:
            let size = px("size")
            guard size >= 1.5 else { return image }
            return image.clampedToExtent().applyingFilter("CIPixellate", parameters: [
                kCIInputScaleKey: size,
                // Blocks start at the picture's corner rather than its centre.
                kCIInputCenterKey: CIVector(x: extent.minX, y: extent.minY),
            ]).cropped(to: extent)

        case .unsupported:
            // Saved by a newer version: kept, but this one can't draw it.
            return image

        default:
            return GamingEffectRenderer.apply(effect, to: image, c)
        }
    }

    // MARK: - Kernels

    /// The app's compiled Metal kernels (EffectKernels.metal).
    static let library: Data? = {
        guard let url = Bundle(for: Compositor.self).url(forResource: "default", withExtension: "metallib") else {
            effectsLog.fault("The app's default.metallib is missing: effects made by its own kernels are skipped")
            return nil
        }
        do {
            return try Data(contentsOf: url)
        } catch {
            effectsLog.fault("default.metallib can't be read: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }()

    /// A kernel from the app's library. A kernel that doesn't load leaves its effect undrawn, so it is said in the log
    /// (motion blur's own under "motion-blur").
    static func kernel<K>(_ name: String, log: Logger = effectsLog, _ make: (String, Data) throws -> K) -> K? {
        guard let data = library else {
            log.fault("Kernel \(name, privacy: .public) not loaded: no default.metallib")
            return nil
        }
        do {
            return try make(name, data)
        } catch {
            log.fault("Kernel \(name, privacy: .public) not loaded: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private static let chromaKernel: CIColorKernel? = kernel("chromaKey") {
        try CIColorKernel(functionName: $0, fromMetalLibraryData: $1)
    }

    private static let flowKernel: CIKernel? = kernel("flowBlur", log: motionBlurLog) {
        try CIKernel(functionName: $0, fromMetalLibraryData: $1)
    }

    /// Blurs the picture along its optical flow, over the shutter's share of a frame.
    private static func flowBlur(_ image: CIImage, _ field: MotionField, shutter: Double, maxTaps: Int) -> CIImage {
        guard shutter > 0, let kernel = flowKernel else { return image }   // a kernel that didn't load is logged once
        let extent = image.extent
        // A limit on how far one pixel is smeared, so the area read around each tile stays bounded.
        let maxLength = max(extent.width, extent.height) * 0.15
        let reach = maxLength + 2
        let scale = field.scale * CGFloat(shutter / 360)
        let blurred = kernel.apply(extent: extent, roiCallback: { index, rect in
            index == 0 ? rect.insetBy(dx: -reach, dy: -reach) : rect.insetBy(dx: -2, dy: -2)
        }, arguments: [image.clampedToExtent(), field.image, scale, maxLength, Double(maxTaps)])
        guard let blurred else {
            motionBlurLog.error("The flowBlur kernel made no picture")
            return image
        }
        return blurred.cropped(to: extent)
    }

    // MARK: - Film grain

    /// Endless random pixels, made once (an image is only a recipe, so this costs nothing to keep).
    private static let noise: CIImage = CIFilter(name: "CIRandomGenerator")?.outputImage
        ?? CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5))

    /// Grain that changes every frame: the picture's colour multiplied by 1 ± amount / 2, so clear parts stay clear.
    private static func grain(_ image: CIImage, amount: Double, size: CGFloat, seed: Time) -> CIImage {
        let extent = image.extent
        // A different part of the noise for every moment of the media.
        var h = UInt64(bitPattern: seed.flicks) &* 0x9E37_79B9_7F4A_7C15
        h ^= h >> 29
        let dx = CGFloat(h % 4096), dy = CGFloat((h >> 20) % 4096)
        let grainSize = max(1, size)
        let a = CGFloat(amount)
        let pattern = noise
            .transformed(by: CGAffineTransform(translationX: -dx, y: -dy))
            .transformed(by: CGAffineTransform(scaleX: grainSize, y: grainSize))
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
            .applyingFilter("CIColorMatrix", parameters: [
                // One grey: every colour channel follows the noise's red.
                "inputRVector": CIVector(x: a, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: a, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: a, y: 0, z: 0, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: 1 - a / 2, y: 1 - a / 2, z: 1 - a / 2, w: 1),
            ])
            .cropped(to: extent)
        return pattern.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: image])
            .cropped(to: extent)
    }
}
