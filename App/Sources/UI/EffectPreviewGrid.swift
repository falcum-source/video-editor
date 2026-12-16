import EditorCore
import Foundation

/// The browser gets its own width inside the inspector's horizontal insets.
/// Retain only the breakpoints so a panel drag doesn't publish every pixel.
struct EffectPreviewGrid: Equatable, Sendable {
    static let gap: CGFloat = 5
    static let minimum: CGFloat = 56
    static let kinds: [EffectKind] = [.motionBlur, .crop] + EffectKind.allCases.filter {
        $0 != .motionBlur && $0 != .crop && !EffectKind.gaming.contains($0)
    }

    let columns: Int
    private let shortGaussian: Bool
    private let shortDirectional: Bool

    init(width: CGFloat, scaledMinimum: CGFloat, accessibility: Bool) {
        let gap = Self.gap
        let minimum = max(Self.minimum, scaledMinimum)
        if !accessibility && width >= 3 * minimum + 2 * gap { columns = 3 }
        else if width >= 2 * minimum + gap { columns = 2 }
        else { columns = 1 }

        let cell = (width + gap) / CGFloat(columns) - gap
        let normalWidth = cell * Self.minimum / minimum
        shortGaussian = !accessibility && normalWidth < 66
        shortDirectional = !accessibility && normalWidth < 78
    }

    static func title(_ kind: EffectKind) -> String {
        kind == .gaussianBlur ? "Gaussian blur" : kind.title
    }

    func caption(_ kind: EffectKind) -> String {
        if shortGaussian && kind == .gaussianBlur { return "Gaussian" }
        if shortDirectional && kind == .directionalBlur { return "Dir. blur" }
        if shortDirectional && kind == .removeBackground { return "Remove BG" }
        if shortGaussian && kind == .kaleidoscope { return "Kaleido." }
        if shortGaussian && kind == .lensDistortion { return "Lens dist." }
        return Self.title(kind)
    }
}

/// The first page retains the familiar shortcut order. Every effect, including
/// the Gaming menu's effects, can also be browsed as a full thumbnail.
enum EffectPreviewCategory: String, CaseIterable {
    case video = "Video effects"
    case blur = "Blur"
    case colour = "Colour"
    case stylize = "Stylize"
    case transform = "Transform"
    case keying = "Keying"
    case all = "All effects"

    var kinds: [EffectKind] {
        switch self {
        case .video: return EffectPreviewGrid.kinds
        case .blur: return [.motionBlur, .gaussianBlur, .directionalBlur, .radialBlur]
        case .colour: return [.glow, .flash, .vignette, .posterize, .invert]
        case .stylize: return [.glitch, .vhs, .rgbSplit, .filmGrain, .pixelate, .outlineGlow, .sharpen]
        case .transform: return [.crop, .mirror, .kaleidoscope, .lensDistortion, .cameraShake, .zoomPunch, .letterbox]
        case .keying: return [.chromaKey, .removeBackground]
        case .all: return Self.alphabetical
        }
    }

    private static let alphabetical = EffectKind.allCases.sorted {
        EffectPreviewGrid.title($0).localizedStandardCompare(EffectPreviewGrid.title($1)) == .orderedAscending
    }
}
