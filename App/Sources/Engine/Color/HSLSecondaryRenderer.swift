import CoreImage
import EditorCore
import Foundation

/// Runs in the grade's Rec. 709 display space. Only the selection is softened,
/// so a blurred key leaves the source picture sharp.
enum HSLSecondaryRenderer {
    private static let point = EffectRenderer.kernel("secondaryPoint") {
        try CIColorKernel(functionName: $0, fromMetalLibraryData: $1)
    }
    private static let selection = EffectRenderer.kernel("secondarySelection") {
        try CIColorKernel(functionName: $0, fromMetalLibraryData: $1)
    }
    private static let correction = EffectRenderer.kernel("secondaryCorrection") {
        try CIColorKernel(functionName: $0, fromMetalLibraryData: $1)
    }

    static func apply(_ image: CIImage, _ s: HSLSecondary) -> CIImage {
        let extent = image.extent
        guard !s.isIdentity, !extent.isEmpty, !extent.isInfinite else { return image }
        let hue = CIVector(x: s.hue, y: s.hueRange, z: s.hueSoftness)
        let sat = CIVector(x: s.saturationLow, y: s.saturationHigh, z: s.saturationSoftness)
        let luma = CIVector(x: s.lumaLow, y: s.lumaHigh, z: s.lumaSoftness)
        let inverted = s.invert ? 1.0 : 0.0
        let preview: CGFloat
        if s.showMask {
            switch s.maskPreview {
            case .colorOnGray: preview = 1
            case .colorOnBlack: preview = 2
            case .whiteOnBlack: preview = 3
            }
        } else {
            preview = 0
        }
        let angle = s.hueShift * .pi / 180
        let warmth = 0.1 * s.temperature, magenta = 0.05 * s.tint
        let turn = CIVector(x: cos(angle), y: sin(angle))
        let settings = CIVector(x: s.saturation, y: s.brightness, z: 1 + s.contrast, w: preview)
        let balance = CIVector(x: warmth + magenta, y: -2 * magenta, z: magenta - warmth)
        let blur = s.blur.isFinite && s.blur > 0
        if !blur, let result = point?.apply(extent: extent, arguments: [
            image, hue, sat, luma, inverted, turn, settings, balance,
        ]) { return result }

        // A blurred key needs both the sharp picture and a separate selection.
        // This path also works without blur if the single-pass kernel is unavailable.
        guard let selection, let correction,
              var mask = selection.apply(extent: extent, arguments: [image, hue, sat, luma, inverted]) else { return image }
        if blur {
            let sigma = min(s.blur, 1) * 0.02 * Double(extent.height)
            mask = mask.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: extent)
        }
        return correction.apply(extent: extent, arguments: [image, mask, turn, settings, balance]) ?? image
    }
}
