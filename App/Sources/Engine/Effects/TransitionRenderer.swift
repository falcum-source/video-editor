import CoreImage
import EditorCore
import Foundation

/// Draws the gaming and short-form transitions (EditorCore's GamingTransitions.swift). Like the older ones in the
/// compositor, each clip of a transition is drawn on its own: the outgoing clip first, the incoming one over it,
/// both already placed in the frame (moved, sized and turned by their clip settings). Here each is moved, blurred or
/// hidden by how far along the transition is.
enum TransitionRenderer {
    /// One clip's placed picture during a transition, `progress` (eased, 0…1) of the way through. nil: not drawn now.
    static func apply(_ picture: CIImage, kind: TransitionKind, role: RenderSegment.LayerTransition.Role,
                      progress e: Double, size: CGSize, time: Time) -> CIImage? {
        let frame = CGRect(origin: .zero, size: size)
        let incoming = role == .incoming
        let pixelScale = size.height / 1080
        // 0 at the ends, 1 at the cut.
        let bump = 1 - abs(2 * e - 1)
        // A picture that fills the frame has its edges stretched when it is moved or shrunk, so no black shows;
        // a smaller one (a picture in picture) keeps its own edges.
        let fills = picture.extent.insetBy(dx: -1, dy: -1).contains(frame)
        func edges(_ image: CIImage) -> CIImage { fills ? image.clampedToExtent() : image }
        func finish(_ image: CIImage, _ area: CGRect) -> CIImage { image.cropped(to: fills ? frame : area) }
        let centre = CGPoint(x: frame.midX, y: frame.midY)
        func around(_ t: CGAffineTransform) -> CGAffineTransform {
            CGAffineTransform(translationX: -centre.x, y: -centre.y).concatenating(t)
                .concatenating(CGAffineTransform(translationX: centre.x, y: centre.y))
        }
        // The two pictures change over near the cut: the incoming one fades in over the outgoing.
        func changeOver() -> Double? {
            if incoming { return smoothstep(0.45, 0.55, e) }
            return e < 0.55 ? 1 : nil
        }
        func faded(_ image: CIImage, _ alpha: Double) -> CIImage {
            alpha >= 0.999 ? image : image.applyingFilter("CIColorMatrix", parameters: [
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(alpha)),
            ])
        }

        switch kind {
        case .zoomIn, .zoomOut:
            guard let alpha = changeOver(), alpha > 0.001 else { return nil }
            // Each picture zooms through the cut: in, the outgoing grows and the incoming grows into place.
            let range = 2.0
            let exponent = incoming ? 2 * (1 - e) : -2 * e
            let scale = CGFloat(pow(range, kind == .zoomIn ? -exponent : exponent))
            let placed = edges(picture).transformed(by: around(CGAffineTransform(scaleX: scale, y: scale)))
            let blurred = zoomBlur(placed, centre: centre, amount: 70 * bump * pixelScale)
            return faded(finish(blurred, picture.extent.applying(around(CGAffineTransform(scaleX: scale, y: scale)))), alpha)

        case .spin:
            guard let alpha = changeOver(), alpha > 0.001 else { return nil }
            // Half a turn out, half a turn in, a little zoomed in at the cut to hide the corners.
            let angle = CGFloat((incoming ? e - 1 : e) * .pi)
            let scale = CGFloat(1 + 0.6 * bump)
            let turn = around(CGAffineTransform(scaleX: scale, y: scale).concatenating(CGAffineTransform(rotationAngle: -angle)))
            var placed = edges(picture).transformed(by: turn)
            if let kernel = GamingEffectRenderer.spinBlurKernel, bump > 0.02 {
                let reach = max(size.width, size.height)
                placed = kernel.apply(extent: fills ? frame : placed.extent.insetBy(dx: -8, dy: -8),
                                      roiCallback: { _, rect in rect.insetBy(dx: -reach, dy: -reach) },
                                      arguments: [placed, CIVector(x: centre.x, y: centre.y), 0.5 * bump, 16.0]) ?? placed
            }
            return faded(finish(placed, picture.extent.applying(turn)), alpha)

        case .whipPanLeft, .whipPanRight, .whipPanUp, .whipPanDown,
             .slideLeft, .slideRight, .slideUp, .slideDown, .pushLeft, .pushRight, .pushUp, .pushDown:
            guard let direction = kind.direction else { return picture }
            let slides: [TransitionKind] = [.slideLeft, .slideRight, .slideUp, .slideDown]
            let whips: [TransitionKind] = [.whipPanLeft, .whipPanRight, .whipPanUp, .whipPanDown]
            let isSlide = slides.contains(kind)
            // A slide brings the incoming picture over the outgoing one, which stays.
            if isSlide, !incoming { return picture }
            let step = direction.vector
            let distance = step.x != 0 ? size.width : size.height
            let along = CGFloat(incoming ? e - 1 : e) * distance
            // Down on the screen is −y in Core Image.
            let move = CGAffineTransform(translationX: CGFloat(step.x) * along, y: -CGFloat(step.y) * along)
            var placed = picture.transformed(by: move)
            if whips.contains(kind) {
                let radius = 120 * CGFloat(bump) * pixelScale
                if radius >= 0.5 {
                    placed = placed.applyingFilter("CIMotionBlur", parameters: [
                        kCIInputRadiusKey: radius, kCIInputAngleKey: step.x != 0 ? 0 : Double.pi / 2,
                    ])
                }
            }
            return placed.cropped(to: picture.extent.applying(move).intersection(frame.insetBy(dx: -1, dy: -1)))

        case .glitch:
            // A hard cut in the middle, hidden by a glitch that peaks there.
            if incoming ? e < 0.5 : e >= 0.5 { return nil }
            let strength = pow(bump, 0.7)
            guard strength > 0.02, let kernel = GamingEffectRenderer.glitchKernel else { return picture }
            let step = EffectMotion.glitchStep(at: time, rate: 24, seed: 3)
            let seed = Double(step % 100_003) / 100
            let area = fills ? frame : picture.extent
            let shift = 80 * pixelScale
            let vector = CIVector(x: area.minX, y: area.minY, z: area.width, w: area.height)
            var out = kernel.apply(extent: area, roiCallback: { _, rect in rect.insetBy(dx: -2 * shift, dy: -2 * shift) },
                                   arguments: [edges(picture), seed, strength, 64 * pixelScale, shift * CGFloat(strength),
                                               1.5 * shift * CGFloat(strength), 24 * pixelScale, vector]) ?? picture
            if let split = GamingEffectRenderer.rgbSplitKernel {
                let amount = 24 * pixelScale * CGFloat(strength)
                out = split.apply(extent: area, roiCallback: { _, rect in rect.insetBy(dx: -amount - 1, dy: -1) },
                                  arguments: [fills ? out.clampedToExtent() : out, CIVector(x: amount, y: 0)]) ?? out
            }
            return out.cropped(to: area)

        case .flash:
            if incoming ? e < 0.5 : e >= 0.5 { return nil }
            // White at the cut, with a bloom that spreads as it brightens.
            let k = bump * bump
            var out = picture
            if k > 0.01 {
                out = out.clampedToExtent().applyingFilter("CIBloom", parameters: [
                    kCIInputRadiusKey: 30 * pixelScale, kCIInputIntensityKey: 1.2 * k,
                ]).cropped(to: picture.extent)
                let white = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: CGFloat(k))).cropped(to: out.extent)
                out = white.applyingFilter("CISourceAtopCompositing", parameters: [kCIInputBackgroundImageKey: out])
            }
            return out

        case .lightLeak:
            // A cross dissolve under warm light that sweeps across the frame.
            let leak = lightLeak(size: size, progress: e, strength: bump)
            let lit = leak.applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: picture])
                .applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: picture])
                .cropped(to: picture.extent)
            return incoming ? faded(lit, e) : lit

        case .lumaFade:
            // The incoming clip shows through from its brightest parts to its darkest.
            guard incoming else { return picture }
            guard let kernel = GamingEffectRenderer.lumaRevealKernel else { return faded(picture, e) }
            return kernel.apply(extent: picture.extent, arguments: [picture, e, 0.2]) ?? picture

        default:
            return picture
        }
    }

    private static func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    private static func zoomBlur(_ image: CIImage, centre: CGPoint, amount: CGFloat) -> CIImage {
        guard amount >= 0.5 else { return image }
        return image.applyingFilter("CIZoomBlur", parameters: [
            kCIInputCenterKey: CIVector(x: centre.x, y: centre.y), kCIInputAmountKey: amount,
        ])
    }

    /// Two soft warm lights crossing the frame, `strength` bright (0…1). Made from gradients: nothing to load.
    static func lightLeak(size: CGSize, progress: Double, strength: Double) -> CIImage {
        let frame = CGRect(origin: .zero, size: size)
        let reach = max(size.width, size.height)
        func light(_ x: Double, _ y: Double, _ radius: Double, _ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CIImage {
            let a = CGFloat(min(max(strength, 0), 1))
            return CIFilter(name: "CIRadialGradient", parameters: [
                kCIInputCenterKey: CIVector(x: CGFloat(x) * size.width, y: CGFloat(y) * size.height),
                "inputRadius0": 0,
                "inputRadius1": CGFloat(radius) * reach,
                "inputColor0": CIColor(red: r * a, green: g * a, blue: b * a, alpha: a),
                "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0),
            ])?.outputImage?.cropped(to: frame) ?? CIImage(color: .clear).cropped(to: frame)
        }
        let p = progress
        let orange = light(-0.2 + 1.3 * p, 0.75 - 0.3 * p, 0.7, 1, 0.55, 0.15)
        let rose = light(1.2 - 1.1 * p, 0.2 + 0.4 * p, 0.55, 1, 0.3, 0.45)
        return orange.applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: rose]).cropped(to: frame)
    }
}
