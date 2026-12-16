import EditorCore
import Foundation

/// A compact list still exposes every parameter, including the three
/// selectors. The underlying effect and its keyframes stay in Core order.
enum RadiantGlowSection: String, CaseIterable {
    case light = "Light"
    case colour = "Colour"
    case output = "Output"

    private static let all = Dictionary(uniqueKeysWithValues: EffectKind.radiantGlow.parameters.map { ($0.key, $0) })

    var parameters: [EffectParameter] {
        let keys: [String]
        switch self {
        case .light: keys = ["radius", "exposure", "threshold", "smoothness", "falloff"]
        case .colour: keys = ["tintAmount", "tintHue", "saturation", "chromatic", "luminanceOnly"]
        case .output: keys = ["quality", "blend", "glowOnly"]
        }
        return keys.compactMap { Self.all[$0] }
    }

    var hint: String {
        switch self {
        case .light: return "Spreads bright highlights into a wide glow in linear light."
        case .colour: return "Raise Tint amount to see the chosen hue."
        case .output: return "Turn on Glow only to hide the original picture."
        }
    }
}

/// A keyframe curve can pass through fractional values between two switch
/// states or quality levels. Report the setting used by the renderer.
struct EffectParameterDisplay {
    private let kind: EffectKind
    private let key: String
    let choices: [String]?
    let step: Double?

    init(_ kind: EffectKind, _ key: String) {
        self.kind = kind
        self.key = key
        choices = kind.options(key)
        step = key == "quality" && (kind == .motionBlur || kind == .radiantGlow) ? 1 : nil
    }

    func value(_ raw: Double) -> Double {
        step != nil || choices != nil ? raw.rounded() : raw
    }

    func reading(_ value: Double, unit: String) -> String {
        if kind == .crop { return value.formatted(.percent.precision(.fractionLength(0...1))) }
        let number = value.formatted(.number.precision(.fractionLength(0...2)))
        if kind == .radiantGlow, key == "exposure" {
            return number + (abs(value) == 1 ? " stop" : " stops")
        }
        return number + unit
    }

    func detail(_ value: Double) -> String? {
        guard step != nil else { return nil }
        if kind == .radiantGlow { return "Up to \(Int(value)) blur levels" }
        switch value {
        case 1: return "Clip transforms only"
        case 2: return "Optical flow at quarter resolution"
        default: return "Optical flow at half resolution"
        }
    }
}
