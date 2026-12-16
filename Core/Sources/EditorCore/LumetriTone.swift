import Foundation

// Lumetri's Basic tone, Creative section and vignette, beside the rest of the grade (ColorGrade.swift). Every number
// is in a small range with 0 (or the default noted) changing nothing. The functions here are the reference the
// renderers follow, on display colours (0…1, Rec. 709 encoded) after the basic correction.

/// Highlights, shadows, whites and blacks: each pushes one part of the tonal range up or down, −1…1.
public struct ColorTone: Hashable, Codable, Sendable {
    public var highlights: Double = 0
    public var shadows: Double = 0
    public var whites: Double = 0
    public var blacks: Double = 0

    public init(highlights: Double = 0, shadows: Double = 0, whites: Double = 0, blacks: Double = 0) {
        self.highlights = highlights; self.shadows = shadows; self.whites = whites; self.blacks = blacks
    }
    public static let identity = ColorTone()
    public var isIdentity: Bool { self == .identity }

    private enum CodingKeys: String, CodingKey { case highlights, shadows, whites, blacks }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v(_ k: CodingKeys) throws -> Double { try c.decodeIfPresent(Double.self, forKey: k) ?? 0 }
        self.init(highlights: try v(.highlights), shadows: try v(.shadows), whites: try v(.whites), blacks: try v(.blacks))
    }

    func clamped() -> ColorTone {
        func c(_ v: Double) -> Double { v.isFinite ? min(max(v, -1), 1) : 0 }
        return ColorTone(highlights: c(highlights), shadows: c(shadows), whites: c(whites), blacks: c(blacks))
    }

    /// The same push added to each channel (so the colour keeps its hue), weighted by where the colour's luma is:
    /// shadows below the middle, highlights above it, blacks and whites near the ends.
    public func apply(_ c: SIMD3<Double>) -> SIMD3<Double> {
        let y = min(max(luma(c), 0), 1)
        let s = 1 - ramp(y, 0, 0.6), h = ramp(y, 0.4, 1)
        let b = 1 - ramp(y, 0, 0.25), w = ramp(y, 0.75, 1)
        let push = 0.25 * (shadows * s + highlights * h) + 0.15 * (blacks * b + whites * w)
        return c + push
    }
}

/// Vibrance, faded film, sharpen and split tints.
public struct CreativeLook: Hashable, Codable, Sendable {
    /// Saturation that grows the dull colours most, −1…1.
    public var vibrance: Double = 0
    /// Lifted blacks and softer contrast, 0…1.
    public var fadedFilm: Double = 0
    /// Edge contrast, −1 (softer) … 1 (sharper); drawn by the renderer.
    public var sharpen: Double = 0
    /// The shadows' and the highlights' tint: a hue (degrees) and how strong (0…1).
    public var shadowTintHue: Double = 0
    public var shadowTintAmount: Double = 0
    public var highlightTintHue: Double = 0
    public var highlightTintAmount: Double = 0
    /// Where shadows end and highlights begin, −1 (more highlights) … 1 (more shadows).
    public var tintBalance: Double = 0

    public init(vibrance: Double = 0, fadedFilm: Double = 0, sharpen: Double = 0, shadowTintHue: Double = 0,
                shadowTintAmount: Double = 0, highlightTintHue: Double = 0, highlightTintAmount: Double = 0,
                tintBalance: Double = 0) {
        self.vibrance = vibrance; self.fadedFilm = fadedFilm; self.sharpen = sharpen
        self.shadowTintHue = shadowTintHue; self.shadowTintAmount = shadowTintAmount
        self.highlightTintHue = highlightTintHue; self.highlightTintAmount = highlightTintAmount
        self.tintBalance = tintBalance
    }
    public static let identity = CreativeLook()
    /// Whether it changes anything (a tint's hue alone, or the balance, doesn't).
    public var isIdentity: Bool {
        vibrance == 0 && fadedFilm == 0 && sharpen == 0 && shadowTintAmount == 0 && highlightTintAmount == 0
    }

    private enum CodingKeys: String, CodingKey {
        case vibrance, fadedFilm, sharpen, shadowTintHue, shadowTintAmount, highlightTintHue, highlightTintAmount, tintBalance
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v(_ k: CodingKeys) throws -> Double { try c.decodeIfPresent(Double.self, forKey: k) ?? 0 }
        self.init(vibrance: try v(.vibrance), fadedFilm: try v(.fadedFilm), sharpen: try v(.sharpen),
                  shadowTintHue: try v(.shadowTintHue), shadowTintAmount: try v(.shadowTintAmount),
                  highlightTintHue: try v(.highlightTintHue), highlightTintAmount: try v(.highlightTintAmount),
                  tintBalance: try v(.tintBalance))
    }

    func clamped() -> CreativeLook {
        func c(_ v: Double, _ low: Double, _ high: Double) -> Double { v.isFinite ? min(max(v, low), high) : 0 }
        func hue(_ v: Double) -> Double { v.isFinite ? v - 360 * (v / 360).rounded(.down) : 0 }
        return CreativeLook(vibrance: c(vibrance, -1, 1), fadedFilm: c(fadedFilm, 0, 1), sharpen: c(sharpen, -1, 1),
                            shadowTintHue: hue(shadowTintHue), shadowTintAmount: c(shadowTintAmount, 0, 1),
                            highlightTintHue: hue(highlightTintHue), highlightTintAmount: c(highlightTintAmount, 0, 1),
                            tintBalance: c(tintBalance, -1, 1))
    }

    /// Vibrance, faded film, then the tints (sharpen is the renderer's).
    public func apply(_ c: SIMD3<Double>) -> SIMD3<Double> {
        var out = c
        if vibrance != 0 {
            let y = luma(out), s = hsvOf(out).s
            out = SIMD3(repeating: y) + (out - y) * max(0, 1 + vibrance * (1 - s))
        }
        if fadedFilm != 0 {
            // Blacks lifted and contrast softened: towards a flatter line through dark grey.
            out += (SIMD3(repeating: 0.12) + out * 0.82 - out) * fadedFilm
        }
        if shadowTintAmount != 0 || highlightTintAmount != 0 {
            let y = min(max(luma(out), 0), 1)
            let pivot = 0.5 + 0.25 * tintBalance
            let shadow = 1 - ramp(y, 0, 2 * pivot), highlight = ramp(y, 2 * pivot - 1, 1)
            func chroma(_ hue: Double) -> SIMD3<Double> { let h = hueColor(hue); return h - luma(h) }
            out += chroma(shadowTintHue) * (0.3 * shadowTintAmount * shadow)
                + chroma(highlightTintHue) * (0.3 * highlightTintAmount * highlight)
        }
        return out
    }
}

/// Lumetri's vignette over the whole frame.
public struct GradeVignette: Hashable, Codable, Sendable {
    /// −1 (darker edges) … 1 (lighter edges).
    public var amount: Double = 0
    /// How far from the middle it starts, 0…1.
    public var midpoint: Double = 0.5
    /// −1 (towards the frame's rectangle) … 1 (a circle).
    public var roundness: Double = 0
    /// How soft its edge is, 0…1.
    public var feather: Double = 0.5

    public init(amount: Double = 0, midpoint: Double = 0.5, roundness: Double = 0, feather: Double = 0.5) {
        self.amount = amount; self.midpoint = midpoint; self.roundness = roundness; self.feather = feather
    }
    public static let none = GradeVignette()
    public var isIdentity: Bool { amount == 0 }

    private enum CodingKeys: String, CodingKey { case amount, midpoint, roundness, feather }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(amount: try c.decodeIfPresent(Double.self, forKey: .amount) ?? 0,
                  midpoint: try c.decodeIfPresent(Double.self, forKey: .midpoint) ?? 0.5,
                  roundness: try c.decodeIfPresent(Double.self, forKey: .roundness) ?? 0,
                  feather: try c.decodeIfPresent(Double.self, forKey: .feather) ?? 0.5)
    }

    func clamped() -> GradeVignette {
        func c(_ v: Double, _ low: Double, _ high: Double, _ normal: Double) -> Double {
            v.isFinite ? min(max(v, low), high) : normal
        }
        return GradeVignette(amount: c(amount, -1, 1, 0), midpoint: c(midpoint, 0, 1, 0.5),
                             roundness: c(roundness, -1, 1, 0), feather: c(feather, 0, 1, 0.5))
    }

    /// How much of the vignette is at a point of the frame, 0 (none) … 1 (full): `x`, `y` from the frame's centre in
    /// frame widths and heights (−0.5…0.5), `aspect` the frame's width over its height.
    public func strength(x: Double, y: Double, aspect: Double) -> Double {
        let a = aspect.isFinite && aspect > 0 ? aspect : 1
        // Rounder: x measured more in frame heights (a circle at 1); squarer: a higher power (a rectangle at −1).
        let xs = abs(x) * 2 * (1 + (a - 1) * max(roundness, 0)), ys = abs(y) * 2
        let p = 2 * pow(4, max(-roundness, 0))
        let d = pow(pow(xs, p) + pow(ys, p), 1 / p)
        let r = 0.3 + 0.7 * midpoint, soft = max(0.01, feather)
        return ramp(d, r - soft / 2, r + soft / 2)
    }

    /// A colour at a point with the vignette: darker edges multiply towards black, lighter ones mix towards white.
    public func apply(_ c: SIMD3<Double>, x: Double, y: Double, aspect: Double) -> SIMD3<Double> {
        let m = strength(x: x, y: y, aspect: aspect) * amount
        return m < 0 ? c * (1 + m) : c + (SIMD3(repeating: 1) - c) * m
    }
}
