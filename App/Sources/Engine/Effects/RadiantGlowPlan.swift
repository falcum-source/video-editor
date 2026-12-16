import EditorCore
import Foundation

/// All dimensions belong to the unplaced picture. Do the planning once
/// per rendered frame, including when a key moves a blur between levels.
struct RadiantGlowPlan {
    struct Level: Equatable {
        let size: CGSize
        let weight: Double
    }

    let levels: [Level]
    let gain: Double
    let threshold: Double
    let knee: Double
    let tint: SIMD3<Double>
    let tintAmount: Double
    let saturation: Double
    let chromatic: Double
    let luminanceOnly: Bool
    let glowOnly: Bool
    let screen: Bool

    init(_ effect: Effect, at time: Time, pixels: CGSize, pixelScale: CGFloat) {
        func value(_ key: String) -> Double { effect.value(key, at: time) }
        gain = exp2(value("exposure"))
        threshold = value("threshold")
        knee = value("smoothness") * threshold
        tint = Self.hue(value("tintHue"))
        tintAmount = value("tintAmount")
        saturation = value("saturation")
        chromatic = value("chromatic")
        luminanceOnly = value("luminanceOnly") >= 0.5
        glowOnly = value("glowOnly") >= 0.5
        screen = value("blend") >= 0.5

        let radius = max(1, value("radius") * Double(pixelScale))
        let width = radius.isFinite ? max(1, Int(log2(radius).rounded())) : 1
        let count = min(12, max(4, Int(value("quality").rounded())))
        var sizes: [CGSize] = []
        var size = pixels
        repeat {
            size = CGSize(width: max(1, floor(size.width / 2)), height: max(1, floor(size.height / 2)))
            sizes.append(size)
        } while min(size.width, size.height) >= 4 && sizes.count < width
        let first = max(0, sizes.count - count)
        let decay = exp2(-2 * value("falloff"))
        var weights = sizes.indices.map { $0 < first ? 0 : pow(decay, Double($0 - first)) }
        let total = weights.reduce(0, +)
        for i in weights.indices { weights[i] /= total }
        levels = sizes.indices.map { Level(size: sizes[$0], weight: weights[$0]) }
    }

    static func hue(_ degrees: Double) -> SIMD3<Double> {
        let h = degrees.truncatingRemainder(dividingBy: 360) / 60
        let x = 1 - abs(h.truncatingRemainder(dividingBy: 2) - 1)
        switch Int(h) {
        case 0: return [1, x, 0]
        case 1: return [x, 1, 0]
        case 2: return [0, 1, x]
        case 3: return [0, x, 1]
        case 4: return [x, 0, 1]
        default: return [1, 0, x]
        }
    }
}

/// A Core Image tile requests only its input neighbourhood, including the
/// extra pixel touched by bilinear reads. Odd dimensions need separate axes.
struct GlowSampling: Sendable {
    let x: CGFloat
    let y: CGFloat
    private let dx: CGFloat
    private let dy: CGFloat

    init(from source: CGSize, to output: CGSize, support: CGFloat, chromatic: Double = 0) {
        x = source.width / output.width
        y = source.height / output.height
        dx = support + 1 + ceil(0.025 * CGFloat(chromatic) * source.width)
        dy = support + 1 + ceil(0.025 * CGFloat(chromatic) * source.height)
    }

    func region(for rect: CGRect) -> CGRect {
        CGRect(x: rect.minX * x, y: rect.minY * y, width: rect.width * x, height: rect.height * y)
            .insetBy(dx: -dx, dy: -dy).integral
    }
}
