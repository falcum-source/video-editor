import CoreImage
import EditorCore
import Foundation

/// Cuts a clip's picture down to what its masks show (the rule is on `Mask` in the core), before the picture is
/// placed, so the masks move with the clip. Then mixes the placed picture with what is under it by its blend mode.
enum MaskRenderer {
    /// The picture with its masks applied, at a source time. `pixelScale`: the picture's pixels per pixel of a
    /// 1080-high frame (the feather is given at 1080, like effect sizes).
    static func apply(_ masks: [Mask], to picture: CIImage, pixelScale: CGFloat, sourceTime: Time) -> CIImage {
        let extent = picture.extent
        guard !masks.isEmpty, extent.width > 0, extent.height > 0, !extent.isInfinite,
              let step = stepKernel, let cut = applyKernel else { return picture }
        // Shown parts first (united), then the inverted ones cut their holes.
        let ordered = masks.filter { !$0.inverted } + masks.filter(\.inverted)
        let start: CIColor = masks.contains { !$0.inverted } ? CIColor(red: 0, green: 0, blue: 0, alpha: 0) : .white
        var shown = CIImage(color: start).cropped(to: extent)
        for mask in ordered {
            func v(_ p: MaskParameter) -> CGFloat { CGFloat(mask.value(p, at: sourceTime)) }
            // The core's position is from the picture's centre with y down; Core Image's y points up.
            let center = CIVector(x: extent.midX + v(.centerX) * extent.width, y: extent.midY - v(.centerY) * extent.height)
            let half = CIVector(x: v(.width) * extent.width / 2, y: v(.height) * extent.height / 2)
            let angle = v(.rotation) * .pi / 180
            let turn = CIVector(x: cos(angle), y: sin(angle))
            let soft = max(1, v(.feather) * pixelScale)
            guard let next = step.apply(extent: extent, arguments: [
                shown, center, half, turn, soft, v(.roundness), mask.shape == .ellipse ? 1.0 : 0.0, v(.opacity),
                mask.inverted ? 1.0 : 0.0,
            ]) else { return picture }
            shown = next
        }
        return cut.apply(extent: extent, arguments: [picture, shown]) ?? picture
    }

    /// `layer` mixed over `background` by a blend mode. Both are premultiplied: a layer made partly see-through
    /// (its opacity, fades, a dissolve) blends only that much, as Core Image's blend filters follow its alpha.
    static func blend(_ layer: CIImage, over background: CIImage, _ mode: BlendMode) -> CIImage {
        guard let name = filterName(mode) else { return layer.composited(over: background) }
        return layer.applyingFilter(name, parameters: [kCIInputBackgroundImageKey: background])
    }

    /// The Core Image filter for a blend mode; nil for normal (plain source-over).
    static func filterName(_ mode: BlendMode) -> String? {
        switch mode {
        case .normal: return nil
        case .multiply: return "CIMultiplyBlendMode"
        case .screen: return "CIScreenBlendMode"
        case .overlay: return "CIOverlayBlendMode"
        case .softLight: return "CISoftLightBlendMode"
        case .hardLight: return "CIHardLightBlendMode"
        case .darken: return "CIDarkenBlendMode"
        case .lighten: return "CILightenBlendMode"
        case .colorDodge: return "CIColorDodgeBlendMode"
        case .colorBurn: return "CIColorBurnBlendMode"
        case .difference: return "CIDifferenceBlendMode"
        case .exclusion: return "CIExclusionBlendMode"
        case .add: return "CIAdditionCompositing"
        case .hue: return "CIHueBlendMode"
        case .saturation: return "CISaturationBlendMode"
        case .color: return "CIColorBlendMode"
        case .luminosity: return "CILuminosityBlendMode"
        }
    }

    private static let stepKernel: CIColorKernel? = EffectRenderer.library.flatMap {
        try? CIColorKernel(functionName: "maskStep", fromMetalLibraryData: $0)
    }

    private static let applyKernel: CIColorKernel? = EffectRenderer.library.flatMap {
        try? CIColorKernel(functionName: "maskApply", fromMetalLibraryData: $0)
    }
}
