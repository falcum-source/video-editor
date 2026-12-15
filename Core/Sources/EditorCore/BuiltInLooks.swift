import Foundation

/// Creative looks that come with the app, made in code (no files to ship). Each is a colour function on display
/// colours 0…1, baked into a 3D table (`cube`) for the engine, as an imported `.cube` would be.
public enum BuiltInLook: String, CaseIterable, Codable, Sendable {
    case tealOrange, warmFilm, coolNight, bleachBypass, vividGaming, blackAndWhite

    public var title: String {
        switch self {
        case .tealOrange: return "Teal & orange"
        case .warmFilm: return "Warm film"
        case .coolNight: return "Cool night"
        case .bleachBypass: return "Bleach bypass"
        case .vividGaming: return "Vivid gaming"
        case .blackAndWhite: return "Black & white"
        }
    }

    /// The table's size: smooth enough for these gentle functions, small enough to make in a few milliseconds.
    public static let cubeSize = 33

    public func cube(size: Int = BuiltInLook.cubeSize) -> CubeLUT {
        CubeLUT.generate(size: size, title: title) { transform($0) }
    }

    /// The look's colour function.
    public func transform(_ input: SIMD3<Double>) -> SIMD3<Double> {
        let c = input.clamped(lowerBound: .init(repeating: 0), upperBound: .init(repeating: 1))
        let y = luma(c)
        switch self {
        case .tealOrange:
            // Shadows towards teal, highlights and skin towards orange, a little more contrast.
            let teal = SIMD3(-0.06, 0.02, 0.05), orange = SIMD3(0.07, 0.01, -0.07)
            let w = smooth(y)
            var out = c + teal * (1 - w) + orange * w
            // Warm hues (skin) get a touch more orange, cool ones more teal.
            let hsv = hsvOf(c)
            let warm = 1 - ramp(min(abs(hsv.h - 30), 360 - abs(hsv.h - 30)), 20, 70)
            out += orange * (0.6 * warm * hsv.s)
            out = sCurve(out, 0.2)
            return saturate(out, 1.1)
        case .warmFilm:
            // Lifted blacks, rolled-off highlights, warm, a little less saturated.
            var out = c * 0.94 + 0.035
            out = SIMD3(out.x * 1.04 + 0.01, out.y * 1.0, out.z * 0.92)
            out = sCurve(out, 0.15)
            out = SIMD3(rollOff(out.x), rollOff(out.y), rollOff(out.z))
            return saturate(out, 0.88)
        case .coolNight:
            // Darker, blue, less colour, highlights a little teal.
            var out = SIMD3(pow(c.x, 1.25), pow(c.y, 1.2), pow(c.z, 1.05))
            out = SIMD3(out.x * 0.85, out.y * 0.95, out.z * 1.08 + 0.02)
            out = saturate(out, 0.7)
            return out + SIMD3(-0.01, 0.015, 0.02) * smooth(y)
        case .bleachBypass:
            // Silver retained: low saturation and hard contrast from the picture's own luma laid over it.
            let desat = saturate(c, 0.4)
            let over = SIMD3(overlay(desat.x, y), overlay(desat.y, y), overlay(desat.z, y))
            return desat + (over - desat) * 0.7
        case .vividGaming:
            // Punchy: strong saturation (most on the duller colours), deep blacks, bright clean highlights.
            let hsv = hsvOf(c)
            let boost = 1.25 + 0.35 * (1 - hsv.s)
            var out = saturate(c, boost)
            out = (out - 0.025) / 0.975
            return sCurve(out, 0.35)
        case .blackAndWhite:
            // A slightly red-filtered mix (skies a touch darker, skin lighter), with a little contrast.
            let g = (c * SIMD3(0.32, 0.6, 0.08)).sum()
            return sCurve(SIMD3(repeating: g), 0.15)
        }
    }
}

private func smooth(_ x: Double) -> Double {
    let t = min(max(x, 0), 1)
    return t * t * (3 - 2 * t)
}

/// Saturation around luma.
private func saturate(_ c: SIMD3<Double>, _ amount: Double) -> SIMD3<Double> {
    let y = luma(c)
    return SIMD3(repeating: y) + (c - y) * amount
}

/// More contrast in the middle, black and white kept.
private func sCurve(_ c: SIMD3<Double>, _ amount: Double) -> SIMD3<Double> {
    func f(_ x: Double) -> Double {
        let t = min(max(x, 0), 1)
        return t + (smooth(t) - t) * amount * 2
    }
    return SIMD3(f(c.x), f(c.y), f(c.z))
}

/// Highlights eased in below 1, as film does.
private func rollOff(_ x: Double) -> Double {
    x < 0.8 ? x : 0.8 + 0.2 * (1 - exp(-(x - 0.8) / 0.2))
}

private func overlay(_ base: Double, _ blend: Double) -> Double {
    base < 0.5 ? 2 * base * blend : 1 - 2 * (1 - base) * (1 - blend)
}
