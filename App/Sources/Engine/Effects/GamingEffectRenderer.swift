import CoreImage
import EditorCore
import Foundation

/// Draws the gaming and short-form effects (EditorCore's GamingEffects.swift) on a clip's own picture. Called by
/// `EffectRenderer` for those kinds. Anything that moves by itself is worked out from the media's own time
/// (`EffectMotion`), so preview and export draw the same frame.
enum GamingEffectRenderer {
    static func apply(_ effect: Effect, to image: CIImage, _ c: EffectRenderer.Context) -> CIImage {
        let extent = image.extent
        let v = EffectSample(effect, at: c.sourceTime)
        func px(_ key: String) -> CGFloat { CGFloat(v(key)) * c.pixelScale }
        var extentVector: CIVector { CIVector(x: extent.minX, y: extent.minY, z: extent.width, w: extent.height) }

        switch effect.kind {
        case .cameraShake:
            let amount = v("amount")
            guard amount > 0.01 else { return image }
            let rotation = v("rotation")
            let shake = EffectMotion.shake(at: c.sourceTime, amount: amount, frequency: v("frequency"),
                                           rotation: rotation, seed: v("seed"))
            // Zoomed just enough (for the most the shake can reach, so it doesn't breathe) that no edge shows.
            let reach = CGFloat(amount) * c.pixelScale
            let turn = CGFloat(rotation) * .pi / 180
            let smallest = min(extent.width, extent.height)
            let cover = 1 + 2 * reach / smallest + abs(sin(turn)) * (extent.width + extent.height) / smallest
            let centre = CGPoint(x: extent.midX, y: extent.midY)
            let move = CGAffineTransform(translationX: -centre.x, y: -centre.y)
                .concatenating(CGAffineTransform(scaleX: cover, y: cover))
                // The editor turns clockwise; Core Image's y points up.
                .concatenating(CGAffineTransform(rotationAngle: -CGFloat(shake.degrees) * .pi / 180))
                .concatenating(CGAffineTransform(translationX: centre.x + CGFloat(shake.x) * c.pixelScale,
                                                 y: centre.y - CGFloat(shake.y) * c.pixelScale))
            return image.clampedToExtent().transformed(by: move).cropped(to: extent)

        case .rgbSplit:
            let amount = px("amount")
            guard amount >= 0.3, let kernel = rgbSplitKernel else { return image }
            let angle = v("angle") * .pi / 180
            let offset = CIVector(x: amount * CGFloat(cos(angle)), y: -amount * CGFloat(sin(angle)))
            let reach = amount + 1
            return kernel.apply(extent: extent, roiCallback: { _, rect in rect.insetBy(dx: -reach, dy: -reach) },
                                arguments: [image.clampedToExtent(), offset])?.cropped(to: extent) ?? image

        case .glitch:
            let intensity = v("intensity")
            guard intensity > 0.001, let kernel = glitchKernel else { return image }
            let step = EffectMotion.glitchStep(at: c.sourceTime, rate: v("rate"), seed: v("seed"))
            let seed = Double(step % 100_003) / 100
            let block = px("blockShift"), slice = px("sliceShift"), jitter = px("colorJitter")
            let reach = max(block, slice) + jitter + 2
            return kernel.apply(extent: extent, roiCallback: { _, rect in rect.insetBy(dx: -reach, dy: -reach) },
                                arguments: [image.clampedToExtent(), seed, intensity, max(px("blockSize"), 2),
                                            block * CGFloat(intensity), slice * CGFloat(intensity),
                                            jitter, extentVector])?.cropped(to: extent) ?? image

        case .zoomPunch:
            func scale(at t: Time) -> Double {
                1 + v("amount", at: t) * EffectMotion.pulse(at: t, rate: v("rate", at: t), decay: v("decay", at: t))
            }
            let now = scale(at: c.sourceTime)
            guard now > 1.0005 else { return image }
            let centre = CGPoint(x: extent.midX, y: extent.midY)
            let zoom = CGAffineTransform(translationX: -centre.x, y: -centre.y)
                .concatenating(CGAffineTransform(scaleX: CGFloat(now), y: CGFloat(now)))
                .concatenating(CGAffineTransform(translationX: centre.x, y: centre.y))
            var out = image.clampedToExtent().transformed(by: zoom)
            // Blurred along the zoom by how fast it changes (over a sixtieth of a second).
            let amount = v("blur")
            guard amount > 0 else { return out.cropped(to: extent) }
            let before = scale(at: c.sourceTime - Time(seconds: 1.0 / 60))
            let speed = abs(now - before)
            let blur = min(CGFloat(amount * speed) * 0.5 * hypot(extent.width, extent.height), 150 * c.pixelScale)
            if blur >= 1 {
                out = out.applyingFilter("CIZoomBlur", parameters: [
                    kCIInputCenterKey: CIVector(x: centre.x, y: centre.y), kCIInputAmountKey: blur,
                ])
            }
            return out.cropped(to: extent)

        case .flash:
            let k = v("amount") * EffectMotion.pulse(at: c.sourceTime, rate: v("rate"), decay: v("decay"))
            guard k > 0.002, let kernel = flashKernel else { return image }
            var out = kernel.apply(extent: extent, arguments: [image, k]) ?? image
            let bloom = v("bloom") * min(k, 1.5)
            if bloom > 0.01 {
                out = out.clampedToExtent().applyingFilter("CIBloom", parameters: [
                    kCIInputRadiusKey: 24 * c.pixelScale, kCIInputIntensityKey: bloom,
                ]).cropped(to: extent)
            }
            return out

        case .vhs:
            guard let kernel = vhsKernel else { return image }
            // The tracking band and the noise move on with the media's time: 30 changes a second.
            let seed = Double(c.sourceTime.flicks / (Time.perSecond / 30) % 100_000)
            let bleed = px("bleed"), amount = v("amount")
            let reach = bleed + 24 * c.pixelScale
            var out = kernel.apply(extent: extent, roiCallback: { _, rect in rect.insetBy(dx: -reach, dy: -2) },
                                   arguments: [image.clampedToExtent(), seed, amount, v("scanlines"), v("lines"),
                                               bleed, v("noise"), extentVector])?.cropped(to: extent) ?? image
            // A little softness, as tape had.
            let soft = 0.8 * c.pixelScale * CGFloat(amount)
            if soft >= 0.3 { out = out.clampedToExtent().applyingGaussianBlur(sigma: Double(soft)).cropped(to: extent) }
            return out

        case .radialBlur:
            let amount = px("amount")
            guard amount >= 0.5 else { return image }
            let centre = CIVector(x: extent.midX + CGFloat(v("centerX")) * extent.width,
                                  y: extent.midY - CGFloat(v("centerY")) * extent.height)
            return image.clampedToExtent().applyingFilter("CIZoomBlur", parameters: [
                kCIInputCenterKey: centre, kCIInputAmountKey: amount,
            ]).cropped(to: extent)

        case .mirror:
            guard let kernel = mirrorKernel else { return image }
            let mode = v("mode").rounded()
            return kernel.apply(extent: extent, roiCallback: { _, _ in extent },
                                arguments: [image, mode, extentVector]) ?? image

        case .kaleidoscope:
            return image.clampedToExtent().applyingFilter("CIKaleidoscope", parameters: [
                "inputCount": max(2, v("segments").rounded()),
                kCIInputCenterKey: CIVector(x: extent.midX, y: extent.midY),
                kCIInputAngleKey: -v("angle") * .pi / 180,
            ]).cropped(to: extent)

        case .outlineGlow:
            return outline(image, width: px("width"), glow: px("glow"), intensity: v("intensity"),
                           color: hsb(v("hue"), v("saturation"), v("brightness")))

        case .lensDistortion:
            let amount = v("amount"), zoom = v("zoom")
            guard abs(amount) > 0.001 || abs(zoom - 1) > 0.001, let kernel = lensKernel else { return image }
            return kernel.apply(extent: extent, roiCallback: { _, _ in extent.insetBy(dx: -extent.width, dy: -extent.height) },
                                arguments: [image.clampedToExtent(), amount, zoom, extentVector])?.cropped(to: extent) ?? image

        case .posterize:
            return image.applyingFilter("CIColorPosterize", parameters: ["inputLevels": max(2, v("levels").rounded())])
                .cropped(to: extent)

        case .invert:
            let amount = v("amount")
            guard amount > 0.001, let kernel = invertKernel else { return image }
            return kernel.apply(extent: extent, arguments: [image, amount]) ?? image

        case .letterbox:
            let ratio = CGFloat(v("ratio")), opacity = v("opacity")
            guard opacity > 0.001, let kernel = letterboxKernel else { return image }
            // Only when the picture is taller than the shape asked for.
            let height = extent.width / ratio
            guard height < extent.height - 0.5 else { return image }
            let bottom = extent.midY - height / 2
            return kernel.apply(extent: extent, arguments: [image, CIVector(x: bottom, y: bottom + height), opacity]) ?? image

        case .crop:
            let left = v("left"), right = v("right"), top = v("top"), bottom = v("bottom")
            guard left > 0.0005 || right > 0.0005 || top > 0.0005 || bottom > 0.0005 else { return image }
            // Keep the original frame even when opposite sides meet. A smaller or empty
            // extent would reposition the surviving pixels when the clip is placed.
            let clear = CIImage(color: .clear).cropped(to: extent)
            guard left + right < 1, top + bottom < 1 else { return clear }
            let x0 = extent.minX + extent.width * CGFloat(left)
            let x1 = extent.maxX - extent.width * CGFloat(right)
            // Core Image measures y upwards.
            let y0 = extent.minY + extent.height * CGFloat(bottom)
            let y1 = extent.maxY - extent.height * CGFloat(top)
            let bounds = CIVector(x: x0, y: y0, z: x1, w: y1)
            let soft = CGFloat(v("feather")) * extent.height
            if let cropped = cropKernel?.apply(extent: extent, arguments: [image, bounds, soft]) {
                return cropped
            }
            // A missing kernel must never reveal the part the editor cut away.
            let kept = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
            return image.cropped(to: kept).composited(over: clear).cropped(to: extent)

        case .removeBackground:
            return BackgroundRemoval.apply(effect, to: image, c)

        default:
            return image
        }
    }

    /// A colour from hue (degrees), saturation and brightness.
    static func hsb(_ hue: Double, _ saturation: Double, _ brightness: Double) -> CIColor {
        let h = (hue.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) / 60
        let c = brightness * saturation, x = c * (1 - abs(h.truncatingRemainder(dividingBy: 2) - 1)), m = brightness - c
        let rgb: (Double, Double, Double)
        switch Int(h) {
        case 0: rgb = (c, x, 0)
        case 1: rgb = (x, c, 0)
        case 2: rgb = (0, c, x)
        case 3: rgb = (0, x, c)
        case 4: rgb = (x, 0, c)
        default: rgb = (c, 0, x)
        }
        let (r, g, b) = rgb
        return CIColor(red: CGFloat(r + m), green: CGFloat(g + m), blue: CGFloat(b + m))
    }

    /// A line and a glow around what the picture covers (its alpha): drawn under the picture, so only the outside
    /// of a cut-out shows them. A picture that covers all of itself gets nothing.
    static func outline(_ image: CIImage, width: CGFloat, glow: CGFloat, intensity: Double, color: CIColor) -> CIImage {
        let extent = image.extent
        guard intensity > 0.001, width >= 0.5 || glow >= 0.5, let tint = tintKernel else { return image }
        let colour = CIVector(x: color.red, y: color.green, z: color.blue, w: 1)
        // Clear outside the picture, so the line also goes round the picture's own edges where it is cut there.
        let padded = image.composited(over: CIImage(color: .clear)).cropped(to: extent.insetBy(dx: -width - glow, dy: -width - glow))
        let grown = width >= 0.5
            ? padded.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: width]) : padded
        guard let line = tint.apply(extent: grown.extent, arguments: [grown, colour]) else { return image }
        var under = line
        if glow >= 0.5 {
            let haze = line.applyingGaussianBlur(sigma: Double(glow) / 2)
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(min(intensity, 2))),
                    "inputRVector": CIVector(x: CGFloat(min(intensity, 2)), y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: CGFloat(min(intensity, 2)), z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(min(intensity, 2)), w: 0),
                ])
            under = line.composited(over: haze)
        }
        if intensity < 1 {
            under = under.applyingFilter("CIColorMatrix", parameters: [
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(intensity)),
            ])
        }
        return image.composited(over: under).cropped(to: extent)
    }

    // MARK: - Kernels (GamingKernels.metal)

    private static func kernel(_ name: String) -> CIKernel? {
        EffectRenderer.library.flatMap { try? CIKernel(functionName: name, fromMetalLibraryData: $0) }
    }
    private static func colorKernel(_ name: String) -> CIColorKernel? {
        EffectRenderer.library.flatMap { try? CIColorKernel(functionName: name, fromMetalLibraryData: $0) }
    }

    static let rgbSplitKernel = kernel("rgbSplit")
    static let glitchKernel = kernel("glitch")
    static let vhsKernel = kernel("vhs")
    static let mirrorKernel = kernel("mirror")
    static let lensKernel = kernel("lensDistortion")
    static let spinBlurKernel = kernel("spinBlur")
    static let lumaRevealKernel = colorKernel("lumaReveal")
    static let invertKernel = colorKernel("invertAmount")
    static let flashKernel = colorKernel("flashKernel")
    static let letterboxKernel = colorKernel("letterbox")
    static let cropKernel = EffectRenderer.kernel("cropCoverage") {
        try CIColorKernel(functionName: $0, fromMetalLibraryData: $1)
    }
    static let tintKernel = colorKernel("tintCoverage")
}
