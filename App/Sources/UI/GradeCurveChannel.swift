import EditorCore

enum GradeCurveChannel: String, CaseIterable {
    case luma = "Luma", red = "Red", green = "Green", blue = "Blue"
    case hue = "Hue vs saturation", hueShift = "Hue vs hue", hueLuma = "Hue vs luma"
    case lumaSat = "Luma vs saturation", satSat = "Saturation vs saturation"

    var path: WritableKeyPath<ColorCurves, [CurvePoint]> {
        switch self {
        case .luma: \.luma.points
        case .red: \.red.points
        case .green: \.green.points
        case .blue: \.blue.points
        case .hue: \.hueVsSaturation.points
        case .hueShift: \.hueVsHue.points
        case .hueLuma: \.hueVsLuma.points
        case .lumaSat: \.lumaVsSaturation.points
        case .satSat: \.saturationVsSaturation.points
        }
    }

    var wraps: Bool { self == .hue || self == .hueShift || self == .hueLuma }
    var level: Bool { self == .lumaSat || self == .satSat }
    var ceiling: Double { wraps || level ? 2 : 1 }

    var input: String {
        if wraps { return "Hue angle" }
        if level { return self == .lumaSat ? "Input luma" : "Input saturation" }
        return "Input"
    }

    var output: String {
        switch self {
        case .hueShift: "Hue shift"
        case .hueLuma: "Luma shift at full saturation"
        case .hue, .lumaSat, .satSat: "Saturation scale"
        default: "Output"
        }
    }

    var range: ClosedRange<Double> {
        switch self {
        case .hueShift: -180...180
        case .hueLuma: -0.5...0.5
        default: 0...ceiling
        }
    }

    func display(_ y: Double) -> Double {
        switch self {
        case .hueShift: (y - 1) * 180
        case .hueLuma: (y - 1) * 0.5
        default: y
        }
    }

    func stored(_ value: Double) -> Double {
        switch self {
        case .hueShift: 1 + value / 180
        case .hueLuma: 1 + value * 2
        default: value
        }
    }

    var defaults: [CurvePoint] {
        if wraps { return (0..<6).map { CurvePoint(Double($0) / 6, 1) } }
        return [0.0, 0.5, 1].map { CurvePoint($0, level ? 1 : $0) }
    }

    func value(_ points: [CurvePoint], at x: Double) -> Double {
        if wraps { return HueCurve(points: points).value(atHue: x) }
        if level { return LevelCurve(points: points).value(at: x) }
        return ToneCurve(points: points).value(at: x)
    }

    func samples(_ points: [CurvePoint], segments: Int) -> [Double] {
        if wraps {
            let ring = HueCurve(points: points).baked(count: segments)
            return ring + ring.prefix(1)
        }
        if level { return LevelCurve(points: points).baked(count: segments + 1) }
        return ToneCurve(points: points).baked(count: segments + 1)
    }
}
