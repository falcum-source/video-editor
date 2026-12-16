import Foundation

// Lumetri-style grading, applied after a clip's basic correction (exposure … tint), in this order:
//   1. colour match (`ColorGrade.match`)
//   2. creative look (`ColorAdjustment.lut`, mixed by its intensity)
//   3. curves: the luma curve, then the red, green and blue curves, then hue vs saturation
//   4. colour wheels: gain, then lift, then gamma
//   5. HSL secondaries (`ColorGrade.secondaries`, in order)
// All of it works on display colours (Rec. 709 encoded, 0…1), as colourists' tools do. The functions here are the
// reference the engine's Metal kernels follow (App/Sources/Engine/Color/ColorKernels.metal).

/// Rec. 709 luma weights.
public let lumaWeights = SIMD3<Double>(0.2126, 0.7152, 0.0722)

@inline(__always) func luma(_ c: SIMD3<Double>) -> Double { (c * lumaWeights).sum() }

// MARK: - Colour wheels

/// One colour wheel (lift, gamma or gain): a push of each channel and of all three together. Each −1…1, 0 does
/// nothing. A wheel's puck is `init(hue:strength:luma:)`; the slider beside it is `luma`.
public struct ColorWheel: Hashable, Codable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double
    /// Added to all three channels.
    public var luma: Double

    public init(red: Double = 0, green: Double = 0, blue: Double = 0, luma: Double = 0) {
        self.red = red; self.green = green; self.blue = blue; self.luma = luma
    }
    public static let neutral = ColorWheel()
    public var isNeutral: Bool { self == .neutral }

    /// A puck position: towards a hue (degrees, 0 red, 120 green, 240 blue) by a strength (0 centre … 1 edge), with
    /// the brightness slider. The colour push keeps luma as it is, so moving the puck only changes the colour.
    public init(hue: Double, strength: Double, luma: Double = 0) {
        let s = min(max(strength.isFinite ? strength : 0, 0), 1)
        let c = hueColor(hue) - SIMD3(repeating: EditorCore.luma(hueColor(hue)))
        // The scale makes the edge of the wheel a strong but usable push.
        let push = c * (0.5 * s)
        self.init(red: push.x, green: push.y, blue: push.z, luma: luma)
    }

    /// Where the puck is: the hue it pushes towards (degrees) and how far (0…1, as `init(hue:strength:luma:)`).
    public var puck: (hue: Double, strength: Double) {
        let c = SIMD3(red, green, blue)
        let chroma = c - SIMD3(repeating: EditorCore.luma(c))
        let hsv = hsvOf(chroma - SIMD3(repeating: chroma.min()))
        // The strongest push (s = 1) for this hue, to measure against.
        let full = hueColor(hsv.h) - SIMD3(repeating: EditorCore.luma(hueColor(hsv.h)))
        let length = (chroma * chroma).sum().squareRoot(), fullLength = (full * full).sum().squareRoot() * 0.5
        return (hsv.h, fullLength > 0 ? min(length / fullLength, 1) : 0)
    }

    /// The push of each channel, the luma included.
    public var offsets: SIMD3<Double> { SIMD3(red, green, blue) + luma }

    func clamped() -> ColorWheel {
        func c(_ v: Double) -> Double { v.isFinite ? min(max(v, -1), 1) : 0 }
        return ColorWheel(red: c(red), green: c(green), blue: c(blue), luma: c(luma))
    }
}

// MARK: - Curves

/// A point of a curve, both 0…1.
public struct CurvePoint: Hashable, Codable, Sendable {
    public var x: Double
    public var y: Double
    public init(_ x: Double, _ y: Double) { self.x = x; self.y = y }
}

/// A tone curve through control points: input 0…1 across, output 0…1 up. Smooth between points without
/// overshooting them (monotone cubic, Fritsch–Carlson); flat beyond the first and last point. With no points (or
/// only the two corners) it changes nothing.
public struct ToneCurve: Hashable, Codable, Sendable {
    /// Sorted by x, no x twice.
    public var points: [CurvePoint]

    public static let maxPoints = 16

    public init(points: [CurvePoint] = []) { self.points = points }
    public static let identity = ToneCurve()

    public var isIdentity: Bool {
        points.isEmpty || points == [CurvePoint(0, 0), CurvePoint(1, 1)]
    }

    public func value(at x: Double) -> Double {
        guard !isIdentity else { return x }
        return MonotoneCubic(points.map { ($0.x, $0.y) }).value(at: x)
    }

    /// `count` values over 0…1, for a look-up table.
    public func baked(count: Int = 256) -> [Double] {
        let n = max(2, count)
        guard !isIdentity else { return (0..<n).map { Double($0) / Double(n - 1) } }
        let spline = MonotoneCubic(points.map { ($0.x, $0.y) })
        return (0..<n).map { spline.value(at: Double($0) / Double(n - 1)) }
    }

    /// Sorted, inside 0…1, finite, at most `maxPoints`; points at the same x keep the last.
    func clamped() -> ToneCurve {
        ToneCurve(points: tidy(points, maxPoints: ToneCurve.maxPoints, yRange: 0...1))
    }
}

/// Hue vs saturation: how much each hue's saturation is multiplied by. x is the hue in turns (0…1: 0 red, 1/3
/// green, 2/3 blue, wrapping round), y the multiplier 0…2 (1 unchanged). The curve wraps from the last point to the
/// first. No points: unchanged.
public struct HueCurve: Hashable, Codable, Sendable {
    public var points: [CurvePoint]

    public init(points: [CurvePoint] = []) { self.points = points }
    public static let identity = HueCurve()

    public var isIdentity: Bool { points.allSatisfy { $0.y == 1 } }

    public func value(atHue hue: Double) -> Double {
        guard !isIdentity else { return 1 }
        if points.count == 1 { return points[0].y }
        let h = hue - hue.rounded(.down)
        // One turn of points each side, so the spline runs smoothly across red.
        let ring = points.map { ($0.x - 1, $0.y) } + points.map { ($0.x, $0.y) } + points.map { ($0.x + 1, $0.y) }
        return MonotoneCubic(ring).value(at: h)
    }

    public func baked(count: Int = 256) -> [Double] {
        let n = max(2, count)
        // Entry i is hue i / n (the table wraps, so the last entry isn't a copy of the first).
        return (0..<n).map { value(atHue: Double($0) / Double(n)) }
    }

    func clamped() -> HueCurve {
        // Points at x = 1 are the same hue as x = 0.
        let wrapped = points.map { CurvePoint($0.x == 1 ? 0 : $0.x, $0.y) }
        return HueCurve(points: tidy(wrapped, maxPoints: ToneCurve.maxPoints, yRange: 0...2, xBelowOne: true))
    }
}

/// A curve of a multiplier over a level that doesn't wrap (luma vs saturation, saturation vs saturation): x 0…1,
/// y the multiplier 0…2 (1 unchanged), flat beyond the first and last point. No points: unchanged.
public struct LevelCurve: Hashable, Codable, Sendable {
    public var points: [CurvePoint]

    public init(points: [CurvePoint] = []) { self.points = points }
    public static let identity = LevelCurve()

    public var isIdentity: Bool { points.allSatisfy { $0.y == 1 } }

    public func value(at x: Double) -> Double {
        guard !isIdentity else { return 1 }
        return MonotoneCubic(points.map { ($0.x, $0.y) }).value(at: x)
    }

    public func baked(count: Int = 256) -> [Double] {
        let n = max(2, count)
        return (0..<n).map { value(at: Double($0) / Double(n - 1)) }
    }

    func clamped() -> LevelCurve { LevelCurve(points: tidy(points, maxPoints: ToneCurve.maxPoints, yRange: 0...2)) }
}

private func tidy(_ points: [CurvePoint], maxPoints: Int, yRange: ClosedRange<Double>, xBelowOne: Bool = false) -> [CurvePoint] {
    var kept: [CurvePoint] = []
    for p in points where p.x.isFinite && p.y.isFinite {
        var x = min(max(p.x, 0), 1)
        if xBelowOne, x >= 1 { x = 0 }
        kept.append(CurvePoint(x, min(max(p.y, yRange.lowerBound), yRange.upperBound)))
    }
    // Stable, so of two points at the same x the later one in the list wins.
    let sorted = kept.enumerated().sorted { ($0.element.x, $0.offset) < ($1.element.x, $1.offset) }.map(\.element)
    var out: [CurvePoint] = []
    for point in sorted {
        if let last = out.last, last.x == point.x { out[out.count - 1] = point } else { out.append(point) }
    }
    return Array(out.prefix(maxPoints))
}

/// Monotone cubic Hermite interpolation (Fritsch–Carlson): passes through every point and never overshoots
/// between two of them.
struct MonotoneCubic {
    private let xs: [Double], ys: [Double], tangents: [Double]

    init(_ points: [(Double, Double)]) {
        xs = points.map(\.0); ys = points.map(\.1)
        let n = xs.count
        guard n >= 2 else { tangents = Array(repeating: 0, count: n); return }
        var slopes = [Double](repeating: 0, count: n - 1)
        for i in 0..<(n - 1) {
            let dx = xs[i + 1] - xs[i]
            slopes[i] = dx > 0 ? (ys[i + 1] - ys[i]) / dx : 0
        }
        var m = [Double](repeating: 0, count: n)
        m[0] = slopes[0]; m[n - 1] = slopes[n - 2]
        for i in 1..<(n - 1) {
            // A point at a peak or a trough is flat, so the curve doesn't swing past it.
            m[i] = slopes[i - 1] * slopes[i] <= 0 ? 0 : (slopes[i - 1] + slopes[i]) / 2
        }
        for i in 0..<(n - 1) {
            if slopes[i] == 0 { m[i] = 0; m[i + 1] = 0; continue }
            let a = m[i] / slopes[i], b = m[i + 1] / slopes[i]
            let s = a * a + b * b
            if s > 9 {
                let t = 3 / s.squareRoot()
                m[i] = t * a * slopes[i]; m[i + 1] = t * b * slopes[i]
            }
        }
        tangents = m
    }

    func value(at x: Double) -> Double {
        guard let first = xs.first, let last = xs.last else { return x }
        if xs.count == 1 || x <= first { return ys[0] }
        if x >= last { return ys[ys.count - 1] }
        var low = 0, high = xs.count - 1
        while high - low > 1 {
            let mid = (low + high) / 2
            if xs[mid] <= x { low = mid } else { high = mid }
        }
        let h = xs[high] - xs[low]
        guard h > 0 else { return ys[high] }
        let t = (x - xs[low]) / h, t2 = t * t, t3 = t2 * t
        return (2 * t3 - 3 * t2 + 1) * ys[low] + (t3 - 2 * t2 + t) * h * tangents[low]
            + (-2 * t3 + 3 * t2) * ys[high] + (t3 - t2) * h * tangents[high]
    }
}

/// The curves section: a luma curve, one curve per channel, and Lumetri's hue and saturation curves.
public struct ColorCurves: Hashable, Codable, Sendable {
    /// Moves each pixel's luma along the curve; its colour moves with it (the same amount added to each channel).
    public var luma: ToneCurve
    public var red: ToneCurve
    public var green: ToneCurve
    public var blue: ToneCurve
    public var hueVsSaturation: HueCurve
    /// Turns each hue by (y − 1) × 180°.
    public var hueVsHue: HueCurve = .identity
    /// Brightens (y > 1) or darkens each hue by (y − 1) × 0.5, in proportion to how saturated the colour is.
    public var hueVsLuma: HueCurve = .identity
    /// Multiplies saturation by how bright the colour is (x is its luma).
    public var lumaVsSaturation: LevelCurve = .identity
    /// Multiplies saturation by how saturated the colour already is (x is its HSV saturation).
    public var saturationVsSaturation: LevelCurve = .identity

    public init(luma: ToneCurve = .identity, red: ToneCurve = .identity, green: ToneCurve = .identity,
                blue: ToneCurve = .identity, hueVsSaturation: HueCurve = .identity, hueVsHue: HueCurve = .identity,
                hueVsLuma: HueCurve = .identity, lumaVsSaturation: LevelCurve = .identity,
                saturationVsSaturation: LevelCurve = .identity) {
        self.luma = luma; self.red = red; self.green = green; self.blue = blue; self.hueVsSaturation = hueVsSaturation
        self.hueVsHue = hueVsHue; self.hueVsLuma = hueVsLuma; self.lumaVsSaturation = lumaVsSaturation
        self.saturationVsSaturation = saturationVsSaturation
    }
    public static let identity = ColorCurves()
    public var isIdentity: Bool {
        luma.isIdentity && red.isIdentity && green.isIdentity && blue.isIdentity && hueVsSaturation.isIdentity
            && hueVsHue.isIdentity && hueVsLuma.isIdentity && lumaVsSaturation.isIdentity && saturationVsSaturation.isIdentity
    }

    private enum CodingKeys: String, CodingKey {
        case luma, red, green, blue, hueVsSaturation, hueVsHue, hueVsLuma, lumaVsSaturation, saturationVsSaturation
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        luma = try c.decodeIfPresent(ToneCurve.self, forKey: .luma) ?? .identity
        red = try c.decodeIfPresent(ToneCurve.self, forKey: .red) ?? .identity
        green = try c.decodeIfPresent(ToneCurve.self, forKey: .green) ?? .identity
        blue = try c.decodeIfPresent(ToneCurve.self, forKey: .blue) ?? .identity
        hueVsSaturation = try c.decodeIfPresent(HueCurve.self, forKey: .hueVsSaturation) ?? .identity
        hueVsHue = try c.decodeIfPresent(HueCurve.self, forKey: .hueVsHue) ?? .identity
        hueVsLuma = try c.decodeIfPresent(HueCurve.self, forKey: .hueVsLuma) ?? .identity
        lumaVsSaturation = try c.decodeIfPresent(LevelCurve.self, forKey: .lumaVsSaturation) ?? .identity
        saturationVsSaturation = try c.decodeIfPresent(LevelCurve.self, forKey: .saturationVsSaturation) ?? .identity
    }

    // The newer curves are written only when set, so curves without them are written as before.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(luma, forKey: .luma); try c.encode(red, forKey: .red)
        try c.encode(green, forKey: .green); try c.encode(blue, forKey: .blue)
        try c.encode(hueVsSaturation, forKey: .hueVsSaturation)
        if hueVsHue != .identity { try c.encode(hueVsHue, forKey: .hueVsHue) }
        if hueVsLuma != .identity { try c.encode(hueVsLuma, forKey: .hueVsLuma) }
        if lumaVsSaturation != .identity { try c.encode(lumaVsSaturation, forKey: .lumaVsSaturation) }
        if saturationVsSaturation != .identity { try c.encode(saturationVsSaturation, forKey: .saturationVsSaturation) }
    }

    func clamped() -> ColorCurves {
        ColorCurves(luma: luma.clamped(), red: red.clamped(), green: green.clamped(), blue: blue.clamped(),
                    hueVsSaturation: hueVsSaturation.clamped(), hueVsHue: hueVsHue.clamped(), hueVsLuma: hueVsLuma.clamped(),
                    lumaVsSaturation: lumaVsSaturation.clamped(), saturationVsSaturation: saturationVsSaturation.clamped())
    }

    /// Whether any hue or saturation curve is set.
    var hasColorCurves: Bool {
        !(hueVsSaturation.isIdentity && hueVsHue.isIdentity && hueVsLuma.isIdentity && lumaVsSaturation.isIdentity
          && saturationVsSaturation.isIdentity)
    }

    /// The reference for the engine's curves kernel.
    public func apply(_ c: SIMD3<Double>) -> SIMD3<Double> {
        var out = c
        if !luma.isIdentity {
            let y = EditorCore.luma(out)
            out += luma.value(at: min(max(y, 0), 1)) - y
        }
        if !red.isIdentity { out.x = red.value(at: out.x) }
        if !green.isIdentity { out.y = green.value(at: out.y) }
        if !blue.isIdentity { out.z = blue.value(at: out.z) }
        // The hue and saturation curves all read the colour as it comes out of the RGB curves: saturation, then
        // hue, then brightness.
        if hasColorCurves {
            let hsv = hsvOf(out)
            let y = EditorCore.luma(out), h = hsv.h / 360
            var k = 1.0
            if !hueVsSaturation.isIdentity { k *= hueVsSaturation.value(atHue: h) }
            if !lumaVsSaturation.isIdentity { k *= lumaVsSaturation.value(at: min(max(y, 0), 1)) }
            if !saturationVsSaturation.isIdentity { k *= saturationVsSaturation.value(at: min(max(hsv.s, 0), 1)) }
            if k != 1 { out = SIMD3(repeating: y) + (out - y) * k }
            if !hueVsHue.isIdentity { out = rotateHue(out, degrees: (hueVsHue.value(atHue: h) - 1) * 180) }
            if !hueVsLuma.isIdentity { out += (hueVsLuma.value(atHue: h) - 1) * 0.5 * min(max(hsv.s, 0), 1) }
        }
        return out
    }
}

// MARK: - HSL secondary

/// A colour range picked by hue, saturation and luma, with soft edges, and a change made only inside it (skin
/// tones warmer, a sky bluer…). `showMask` draws what is picked in colour and everything else grey.
public struct HSLSecondary: Hashable, Codable, Sendable {
    /// The picked hue's centre, degrees (0 red, 120 green, 240 blue).
    public var hue: Double = 30
    /// How far either side of the centre is fully picked, degrees 0…180.
    public var hueRange: Double = 25
    /// How far beyond that it fades out, degrees 0…180.
    public var hueSoftness: Double = 20
    /// Picked saturations (HSV, 0…1), with a fade of `saturationSoftness` beyond each end.
    public var saturationLow: Double = 0.1
    public var saturationHigh: Double = 1
    public var saturationSoftness: Double = 0.1
    /// Picked lumas (0…1), with a fade of `lumaSoftness` beyond each end.
    public var lumaLow: Double = 0
    public var lumaHigh: Double = 1
    public var lumaSoftness: Double = 0.1
    /// Changes everything except the picked range.
    public var invert: Bool = false
    /// Turns hues inside the range, degrees −180…180.
    public var hueShift: Double = 0
    /// Multiplies saturation inside the range, 0…2.
    public var saturation: Double = 1
    /// Added to the brightness inside the range, −1…1.
    public var brightness: Double = 0
    /// Shows the picked range (in colour, the rest grey) instead of the change.
    public var showMask: Bool = false
    /// How the picked range is shown while `showMask` is on.
    public var maskPreview: SecondaryPreview = .colorOnGray
    /// Softens the key's edges in the picture, 0…1 (the renderer blurs the mask; 1 is about 2% of the frame's height).
    public var blur: Double = 0
    /// Warmer (1) or cooler (−1) inside the range.
    public var temperature: Double = 0
    /// More magenta (1) or greener (−1) inside the range.
    public var tint: Double = 0
    /// More (1) or less (−1) contrast inside the range, around middle grey.
    public var contrast: Double = 0

    public init() {}
    public init(hue: Double, hueRange: Double = 25, hueSoftness: Double = 20) {
        self.hue = hue; self.hueRange = hueRange; self.hueSoftness = hueSoftness
    }

    private enum CodingKeys: String, CodingKey {
        case hue, hueRange, hueSoftness, saturationLow, saturationHigh, saturationSoftness, lumaLow, lumaHigh
        case lumaSoftness, invert, hueShift, saturation, brightness, showMask
        case maskPreview, blur, temperature, tint, contrast
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = HSLSecondary()
        func v(_ key: CodingKeys, _ fallback: Double) throws -> Double { try c.decodeIfPresent(Double.self, forKey: key) ?? fallback }
        hue = try v(.hue, d.hue); hueRange = try v(.hueRange, d.hueRange); hueSoftness = try v(.hueSoftness, d.hueSoftness)
        saturationLow = try v(.saturationLow, d.saturationLow); saturationHigh = try v(.saturationHigh, d.saturationHigh)
        saturationSoftness = try v(.saturationSoftness, d.saturationSoftness)
        lumaLow = try v(.lumaLow, d.lumaLow); lumaHigh = try v(.lumaHigh, d.lumaHigh)
        lumaSoftness = try v(.lumaSoftness, d.lumaSoftness)
        invert = try c.decodeIfPresent(Bool.self, forKey: .invert) ?? false
        hueShift = try v(.hueShift, 0); saturation = try v(.saturation, 1); brightness = try v(.brightness, 0)
        showMask = try c.decodeIfPresent(Bool.self, forKey: .showMask) ?? false
        // A preview style from a newer version is shown as the plain one.
        maskPreview = (try? c.decodeIfPresent(SecondaryPreview.self, forKey: .maskPreview)) ?? .colorOnGray
        blur = try v(.blur, 0); temperature = try v(.temperature, 0); tint = try v(.tint, 0); contrast = try v(.contrast, 0)
    }

    // The newer settings are written only when set, so a secondary without them is written as before.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(hue, forKey: .hue); try c.encode(hueRange, forKey: .hueRange); try c.encode(hueSoftness, forKey: .hueSoftness)
        try c.encode(saturationLow, forKey: .saturationLow); try c.encode(saturationHigh, forKey: .saturationHigh)
        try c.encode(saturationSoftness, forKey: .saturationSoftness)
        try c.encode(lumaLow, forKey: .lumaLow); try c.encode(lumaHigh, forKey: .lumaHigh)
        try c.encode(lumaSoftness, forKey: .lumaSoftness); try c.encode(invert, forKey: .invert)
        try c.encode(hueShift, forKey: .hueShift); try c.encode(saturation, forKey: .saturation)
        try c.encode(brightness, forKey: .brightness); try c.encode(showMask, forKey: .showMask)
        if maskPreview != .colorOnGray { try c.encode(maskPreview, forKey: .maskPreview) }
        if blur != 0 { try c.encode(blur, forKey: .blur) }
        if temperature != 0 { try c.encode(temperature, forKey: .temperature) }
        if tint != 0 { try c.encode(tint, forKey: .tint) }
        if contrast != 0 { try c.encode(contrast, forKey: .contrast) }
    }

    /// Whether it changes the picture at all (the key's blur alone doesn't).
    public var isIdentity: Bool {
        !showMask && hueShift == 0 && saturation == 1 && brightness == 0 && temperature == 0 && tint == 0 && contrast == 0
    }

    func clamped() -> HSLSecondary {
        func c(_ v: Double, _ low: Double, _ high: Double, _ normal: Double) -> Double {
            v.isFinite ? min(max(v, low), high) : normal
        }
        var s = self
        s.hue = hue.isFinite ? hue - 360 * (hue / 360).rounded(.down) : 30
        s.hueRange = c(hueRange, 0, 180, 25); s.hueSoftness = c(hueSoftness, 0, 180, 20)
        s.saturationLow = c(saturationLow, 0, 1, 0); s.saturationHigh = c(saturationHigh, 0, 1, 1)
        s.saturationSoftness = c(saturationSoftness, 0, 1, 0.1)
        s.lumaLow = c(lumaLow, 0, 1, 0); s.lumaHigh = c(lumaHigh, 0, 1, 1); s.lumaSoftness = c(lumaSoftness, 0, 1, 0.1)
        if s.saturationLow > s.saturationHigh { swap(&s.saturationLow, &s.saturationHigh) }
        if s.lumaLow > s.lumaHigh { swap(&s.lumaLow, &s.lumaHigh) }
        s.hueShift = c(hueShift, -180, 180, 0); s.saturation = c(saturation, 0, 2, 1); s.brightness = c(brightness, -1, 1, 0)
        s.blur = c(blur, 0, 1, 0); s.temperature = c(temperature, -1, 1, 0); s.tint = c(tint, -1, 1, 0)
        s.contrast = c(contrast, -1, 1, 0)
        return s
    }

    /// How much a colour is picked, 0…1 (inverted already).
    public func mask(_ c: SIMD3<Double>) -> Double {
        let hsv = hsvOf(c)
        var d = abs(hsv.h - hue).truncatingRemainder(dividingBy: 360)
        d = min(d, 360 - d)
        let mh = 1 - ramp(d, hueRange, hueRange + hueSoftness)
        let ms = ramp(hsv.s, saturationLow - saturationSoftness, saturationLow)
            * (1 - ramp(hsv.s, saturationHigh, saturationHigh + saturationSoftness))
        let y = luma(c)
        let ml = ramp(y, lumaLow - lumaSoftness, lumaLow) * (1 - ramp(y, lumaHigh, lumaHigh + lumaSoftness))
        let m = mh * ms * ml
        return invert ? 1 - m : m
    }

    /// The reference for the engine's secondary kernel.
    public func apply(_ c: SIMD3<Double>) -> SIMD3<Double> {
        let m = mask(c)
        let y = luma(c)
        if showMask {
            switch maskPreview {
            case .colorOnGray: return SIMD3(repeating: y) + (c - y) * m
            case .colorOnBlack: return c * m
            case .whiteOnBlack: return SIMD3(repeating: m)
            }
        }
        var out = rotateHue(c, degrees: hueShift)
        let y2 = luma(out)
        out = SIMD3(repeating: y2) + (out - y2) * saturation + brightness
        if contrast != 0 { out = (out - 0.5) * (1 + contrast) + 0.5 }
        if temperature != 0 || tint != 0 {
            out += SIMD3(0.1 * temperature + 0.05 * tint, -0.1 * tint, -0.1 * temperature + 0.05 * tint)
        }
        return c + (out - c) * m
    }

    /// The range picked from colours sampled in the picture (the eyedropper, dragged across what to pick): the hue
    /// centred on the samples' (weighted by how saturated each is), wide enough for all of them, and the saturation
    /// and luma ranges around them. Everything else (softness, invert, the change) is kept from `self`. Nil for no
    /// samples.
    public func picked(from samples: [SIMD3<Double>]) -> HSLSecondary? {
        let samples = samples.filter { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }
            .map { SIMD3(min(max($0.x, 0), 1), min(max($0.y, 0), 1), min(max($0.z, 0), 1)) }
        guard !samples.isEmpty else { return nil }
        var s = self
        let hsv = samples.map(hsvOf)
        var sx = 0.0, sy = 0.0
        for c in hsv where c.s > 0.05 {
            sx += c.s * cos(c.h * .pi / 180); sy += c.s * sin(c.h * .pi / 180)
        }
        if (sx * sx + sy * sy).squareRoot() > 1e-9 {
            var centre = atan2(sy, sx) * 180 / .pi
            if centre < 0 { centre += 360 }
            var widest = 0.0
            for c in hsv where c.s > 0.05 {
                var d = abs(c.h - centre).truncatingRemainder(dividingBy: 360)
                d = Swift.min(d, 360 - d)
                widest = Swift.max(widest, d)
            }
            s.hue = centre
            s.hueRange = Swift.min(180, widest + 5)
        } else {
            // Only greys: every hue.
            s.hueRange = 180
        }
        let sats = hsv.map(\.s), lumas = samples.map(luma)
        s.saturationLow = Swift.max(0, sats.min()! - 0.05); s.saturationHigh = Swift.min(1, sats.max()! + 0.05)
        s.lumaLow = Swift.max(0, lumas.min()! - 0.05); s.lumaHigh = Swift.min(1, lumas.max()! + 0.05)
        return s.clamped()
    }
}

/// How an HSL secondary's picked range is shown while its mask is on (Lumetri's key preview).
public enum SecondaryPreview: String, Codable, CaseIterable, Sendable {
    /// The picked colours in colour, the rest grey.
    case colorOnGray
    /// The picked colours in colour, the rest black.
    case colorOnBlack
    /// The key itself: white where picked, black elsewhere.
    case whiteOnBlack

    public var title: String {
        switch self {
        case .colorOnGray: return "Colour / grey"
        case .colorOnBlack: return "Colour / black"
        case .whiteOnBlack: return "White / black"
        }
    }
}

/// 0 at or below `a`, 1 at or above `b`, smooth in between; a step at `a` when the two meet.
func ramp(_ x: Double, _ a: Double, _ b: Double) -> Double {
    if b <= a { return x >= a ? 1 : 0 }
    let t = min(max((x - a) / (b - a), 0), 1)
    return t * t * (3 - 2 * t)
}

/// Turns a colour's hue round the grey axis (luma kept roughly; the channels' average exactly).
func rotateHue(_ c: SIMD3<Double>, degrees: Double) -> SIMD3<Double> {
    guard degrees != 0 else { return c }
    let a = degrees * .pi / 180, cosA = cos(a), sinA = sin(a)
    let k = 1 / 3.0, s = (1 / 3.0).squareRoot()
    // Rodrigues' rotation about (1, 1, 1) / √3.
    let m0 = SIMD3(cosA + (1 - cosA) * k, k * (1 - cosA) - s * sinA, k * (1 - cosA) + s * sinA)
    let m1 = SIMD3(k * (1 - cosA) + s * sinA, cosA + k * (1 - cosA), k * (1 - cosA) - s * sinA)
    let m2 = SIMD3(k * (1 - cosA) - s * sinA, k * (1 - cosA) + s * sinA, cosA + k * (1 - cosA))
    return SIMD3((m0 * c).sum(), (m1 * c).sum(), (m2 * c).sum())
}

/// Hue in degrees 0..<360, saturation and value 0…1 (HSV).
func hsvOf(_ c: SIMD3<Double>) -> (h: Double, s: Double, v: Double) {
    let hi = c.max(), lo = c.min(), delta = hi - lo
    var h = 0.0
    if delta > 0 {
        if hi == c.x { h = ((c.y - c.z) / delta).truncatingRemainder(dividingBy: 6) }
        else if hi == c.y { h = (c.z - c.x) / delta + 2 }
        else { h = (c.x - c.y) / delta + 4 }
        h *= 60
        if h < 0 { h += 360 }
    }
    return (h, hi > 0 ? delta / hi : 0, hi)
}

/// The fully saturated, full-brightness colour of a hue (degrees).
func hueColor(_ degrees: Double) -> SIMD3<Double> {
    let h = (degrees.isFinite ? degrees : 0) / 60
    let hh = h - 6 * (h / 6).rounded(.down)
    func ch(_ n: Double) -> Double {
        let k = (n + hh).truncatingRemainder(dividingBy: 6)
        return 1 - max(0, min(k, 4 - k, 1))
    }
    return SIMD3(ch(5), ch(3), ch(1))
}

// MARK: - Colour match

/// The colour of a picture in Lab: each channel's mean and standard deviation.
public struct LabStats: Hashable, Codable, Sendable {
    public var mean: SIMD3<Double>
    public var deviation: SIMD3<Double>
    public init(mean: SIMD3<Double>, deviation: SIMD3<Double>) { self.mean = mean; self.deviation = deviation }
}

/// "Match to": moves this clip's colour statistics (after its basic correction) onto a reference frame's, per Lab
/// channel (Reinhard's colour transfer).
public struct ColorMatch: Hashable, Codable, Sendable {
    /// This clip's frame, as analysed.
    public var source: LabStats
    /// The reference clip's frame.
    public var target: LabStats
    /// 0 (no change) … 1 (full match).
    public var strength: Double
    /// Matches the lightness too (else only colour).
    public var matchesLightness: Bool

    public init(source: LabStats, target: LabStats, strength: Double = 1, matchesLightness: Bool = true) {
        self.source = source; self.target = target; self.strength = strength; self.matchesLightness = matchesLightness
    }

    public func apply(_ c: SIMD3<Double>) -> SIMD3<Double> {
        var lab = Lab.from(c)
        for i in 0..<3 where i > 0 || matchesLightness {
            // Far-off ratios (a flat grey frame) would blow the picture up.
            let ratio = source.deviation[i] > 1e-6 ? min(max(target.deviation[i] / source.deviation[i], 0.25), 4) : 1
            lab[i] = (lab[i] - source.mean[i]) * ratio + target.mean[i]
        }
        let matched = Lab.toRGB(lab)
        return c + (matched - c) * min(max(strength, 0), 1)
    }

    /// The match baked into a 3D table for the engine.
    public func cube(size: Int = 33) -> CubeLUT { CubeLUT.generate(size: size) { apply($0) } }

    func clamped() -> ColorMatch {
        var m = self
        m.strength = strength.isFinite ? min(max(strength, 0), 1) : 1
        return m
    }
}

/// CIE Lab (D65) of display colours (sRGB / Rec. 709 primaries, sRGB curve).
enum Lab {
    static func linear(_ v: Double) -> Double {
        v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }
    static func encoded(_ v: Double) -> Double {
        v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055
    }
    private static let white = SIMD3<Double>(0.95047, 1, 1.08883)

    static func from(_ c: SIMD3<Double>) -> SIMD3<Double> {
        let l = SIMD3(linear(c.x), linear(c.y), linear(c.z))
        let xyz = SIMD3(0.4124564 * l.x + 0.3575761 * l.y + 0.1804375 * l.z,
                        0.2126729 * l.x + 0.7151522 * l.y + 0.0721750 * l.z,
                        0.0193339 * l.x + 0.1191920 * l.y + 0.9503041 * l.z) / white
        func f(_ t: Double) -> Double { t > 216 / 24389.0 ? cbrt(t) : (24389 / 27.0 * t + 16) / 116 }
        let fx = f(xyz.x), fy = f(xyz.y), fz = f(xyz.z)
        return SIMD3(116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz))
    }

    static func toRGB(_ lab: SIMD3<Double>) -> SIMD3<Double> {
        let fy = (lab.x + 16) / 116, fx = fy + lab.y / 500, fz = fy - lab.z / 200
        func g(_ t: Double) -> Double { t * t * t > 216 / 24389.0 ? t * t * t : (116 * t - 16) / (24389 / 27.0) }
        let xyz = SIMD3(g(fx), g(fy), g(fz)) * white
        let l = SIMD3(3.2404542 * xyz.x - 1.5371385 * xyz.y - 0.4985314 * xyz.z,
                      -0.9692660 * xyz.x + 1.8760108 * xyz.y + 0.0415560 * xyz.z,
                      0.0556434 * xyz.x - 0.2040259 * xyz.y + 1.0572252 * xyz.z)
        return SIMD3(encoded(max(l.x, 0)), encoded(max(l.y, 0)), encoded(max(l.z, 0)))
    }
}

// MARK: - The grade

/// A part of the grade that can be switched off without losing its settings (Lumetri's per-section switch).
public enum GradeSection: String, Codable, CaseIterable, Hashable, Sendable {
    case tone, creative, curves, wheels, secondary, vignette
}

/// Everything Lumetri-style a clip has on top of its basic correction and creative look. See the order at the
/// top of this file.
public struct ColorGrade: Hashable, Codable, Sendable {
    public var match: ColorMatch?
    public var curves: ColorCurves
    /// Shadows: moves blacks most and leaves white where it is.
    public var lift: ColorWheel
    /// Midtones: bends the middle and leaves black and white where they are.
    public var gamma: ColorWheel
    /// Highlights: scales the whole range, so white moves most and black stays.
    public var gain: ColorWheel
    /// HSL secondaries, applied in order, each keyed on the colour the one before gave (Lumetri instances stacked).
    public var secondaries: [HSLSecondary] = []
    /// The first secondary (setting nil takes them all away), for code that knows only one.
    public var secondary: HSLSecondary? {
        get { secondaries.first }
        set {
            guard let newValue else { secondaries = []; return }
            if secondaries.isEmpty { secondaries = [newValue] } else { secondaries[0] = newValue }
        }
    }
    /// The most secondaries a grade keeps.
    public static let maxSecondaries = 8
    /// Lumetri's Basic tone: highlights, shadows, whites and blacks (LumetriTone.swift).
    public var tone: ColorTone = .identity
    /// Lumetri's Creative section: vibrance, faded film, sharpen and the shadow and highlight tints.
    public var creative: CreativeLook = .identity
    /// Lumetri's vignette, over the whole frame.
    public var vignette: GradeVignette = .none
    /// Sections switched off: kept, but not drawn. In `GradeSection.allCases` order, each once.
    public var off: [GradeSection] = []

    public init(match: ColorMatch? = nil, curves: ColorCurves = .identity, lift: ColorWheel = .neutral,
                gamma: ColorWheel = .neutral, gain: ColorWheel = .neutral, secondary: HSLSecondary? = nil,
                secondaries: [HSLSecondary] = [],
                tone: ColorTone = .identity, creative: CreativeLook = .identity, vignette: GradeVignette = .none, off: [GradeSection] = []) {
        self.off = off; self.tone = tone; self.creative = creative; self.vignette = vignette
        self.match = match; self.curves = curves; self.lift = lift; self.gamma = gamma; self.gain = gain
        self.secondaries = secondaries.isEmpty ? (secondary.map { [$0] } ?? []) : secondaries
    }
    public static let identity = ColorGrade()
    public var isIdentity: Bool {
        match == nil && curves.isIdentity && wheelsAreNeutral && secondaries.allSatisfy(\.isIdentity)
            && tone.isIdentity && creative.isIdentity && vignette.isIdentity && off.isEmpty
    }

    public func isOn(_ section: GradeSection) -> Bool { !off.contains(section) }

    /// What is drawn: the grade with its switched-off sections reset. Renderers draw this, not the grade itself.
    public var active: ColorGrade {
        if off.isEmpty { return self }
        var g = self
        g.off = []
        for section in off {
            switch section {
            case .tone: g.tone = .identity
            case .creative: g.creative = .identity
            case .curves: g.curves = .identity
            case .wheels: g.lift = .neutral; g.gamma = .neutral; g.gain = .neutral
            case .secondary: g.secondaries = []
            case .vignette: g.vignette = .none
            }
        }
        return g
    }
    public var wheelsAreNeutral: Bool { lift.isNeutral && gamma.isNeutral && gain.isNeutral }

    private enum CodingKeys: String, CodingKey { case match, curves, lift, gamma, gain, secondary, secondaries, tone, creative, vignette, off }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        match = try c.decodeIfPresent(ColorMatch.self, forKey: .match)
        curves = try c.decodeIfPresent(ColorCurves.self, forKey: .curves) ?? .identity
        lift = try c.decodeIfPresent(ColorWheel.self, forKey: .lift) ?? .neutral
        gamma = try c.decodeIfPresent(ColorWheel.self, forKey: .gamma) ?? .neutral
        gain = try c.decodeIfPresent(ColorWheel.self, forKey: .gain) ?? .neutral
        // Files from before several secondaries have one, as `secondary`; newer ones with more than one have the
        // list (and its first as `secondary`, for older apps).
        if let list = try c.decodeIfPresent([HSLSecondary].self, forKey: .secondaries) {
            secondaries = list
        } else {
            secondaries = try c.decodeIfPresent(HSLSecondary.self, forKey: .secondary).map { [$0] } ?? []
        }
        tone = try c.decodeIfPresent(ColorTone.self, forKey: .tone) ?? .identity
        creative = try c.decodeIfPresent(CreativeLook.self, forKey: .creative) ?? .identity
        vignette = try c.decodeIfPresent(GradeVignette.self, forKey: .vignette) ?? .none
        // A section name this version doesn't know (from a newer app) is dropped rather than failing the file.
        let names = try c.decodeIfPresent([String].self, forKey: .off) ?? []
        off = GradeSection.allCases.filter { names.contains($0.rawValue) }
    }

    // The Lumetri sections are written only when set, so a grade without them is written as before.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(match, forKey: .match)
        try c.encode(curves, forKey: .curves)
        try c.encode(lift, forKey: .lift)
        try c.encode(gamma, forKey: .gamma)
        try c.encode(gain, forKey: .gain)
        try c.encodeIfPresent(secondaries.first, forKey: .secondary)
        if secondaries.count > 1 { try c.encode(secondaries, forKey: .secondaries) }
        if tone != .identity { try c.encode(tone, forKey: .tone) }
        if creative != .identity { try c.encode(creative, forKey: .creative) }
        if vignette != .none { try c.encode(vignette, forKey: .vignette) }
        if !off.isEmpty { try c.encode(off, forKey: .off) }
    }

    func clamped() -> ColorGrade {
        ColorGrade(match: match?.clamped(), curves: curves.clamped(), lift: lift.clamped(), gamma: gamma.clamped(),
                   gain: gain.clamped(), secondaries: Array(secondaries.prefix(ColorGrade.maxSecondaries).map { $0.clamped() }), tone: tone.clamped(), creative: creative.clamped(),
                   vignette: vignette.clamped(), off: GradeSection.allCases.filter(off.contains))
    }

    /// The colour wheels, the reference for the engine's wheels kernel: per channel x·(1 + gain), then
    /// + lift·(1 − x), then x^(2^−gamma) (sign kept for values below 0).
    public static func applyWheels(_ c: SIMD3<Double>, lift: ColorWheel, gamma: ColorWheel, gain: ColorWheel) -> SIMD3<Double> {
        let l = lift.offsets, g = gain.offsets, e = gamma.offsets
        var out = SIMD3<Double>()
        for i in 0..<3 {
            var x = c[i] * (1 + g[i])
            x += l[i] * (1 - x)
            let p = pow(2, -e[i])
            x = x < 0 ? -pow(-x, p) : pow(x, p)
            out[i] = x
        }
        return out
    }

    /// Steps 3–5 (curves, wheels, secondary). The match and the creative look come before:
    /// `ColorAdjustment.applyGrade`.
    public func applyAfterLook(_ c: SIMD3<Double>) -> SIMD3<Double> {
        var out = curves.apply(c)
        if !wheelsAreNeutral { out = ColorGrade.applyWheels(out, lift: lift, gamma: gamma, gain: gain) }
        for secondary in secondaries where !secondary.isIdentity { out = secondary.apply(out) }
        return out
    }
}

// MARK: - The creative look's reference

/// A creative look (`.cube` file or a built-in look) on a clip, by id. Imported tables live in the project's
/// folder (`LUTs/<id>.cube`), so a duplicated project keeps them.
public struct LUTReference: Hashable, Codable, Sendable {
    /// A built-in look's `"builtin.<BuiltInLook raw value>"`, or an imported table's UUID string.
    public var id: String
    /// What to show for it (the file's TITLE or name).
    public var name: String
    /// How much of the look is mixed in, 0…1.
    public var intensity: Double
    /// Animation of the intensity, in the clip's source time; empty: not animated.
    public var intensityKeyframes: [Keyframe]

    public init(id: String, name: String, intensity: Double = 1, intensityKeyframes: [Keyframe] = []) {
        self.id = id; self.name = name; self.intensity = intensity; self.intensityKeyframes = intensityKeyframes
    }

    public static func builtIn(_ look: BuiltInLook, intensity: Double = 1) -> LUTReference {
        LUTReference(id: "builtin." + look.rawValue, name: look.title, intensity: intensity)
    }

    public static func imported(_ id: UUID, name: String, intensity: Double = 1) -> LUTReference {
        LUTReference(id: id.uuidString, name: name, intensity: intensity)
    }

    public var builtInLook: BuiltInLook? {
        id.hasPrefix("builtin.") ? BuiltInLook(rawValue: String(id.dropFirst(8))) : nil
    }
    public var importedID: UUID? { UUID(uuidString: id) }

    /// The intensity at a source time (animated when it has keyframes).
    public func intensity(at sourceTime: Time) -> Double {
        min(max(Keyframe.value(intensityKeyframes, at: sourceTime, fallback: intensity), 0), 1)
    }

    private enum CodingKeys: String, CodingKey { case id, name, intensity, intensityKeyframes }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        intensity = try c.decodeIfPresent(Double.self, forKey: .intensity) ?? 1
        intensityKeyframes = try c.decodeIfPresent([Keyframe].self, forKey: .intensityKeyframes) ?? []
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(intensity, forKey: .intensity)
        if !intensityKeyframes.isEmpty { try c.encode(intensityKeyframes, forKey: .intensityKeyframes) }
    }

    func clamped() -> LUTReference {
        var r = self
        r.intensity = intensity.isFinite ? min(max(intensity, 0), 1) : 1
        var keys = intensityKeyframes.filter { $0.value.isFinite }.map { k -> Keyframe in
            var k = k; k.value = min(max(k.value, 0), 1); k.easing = k.easing.normalized; return k
        }
        keys.sort { $0.time < $1.time }
        var unique: [Keyframe] = []
        for k in keys { if unique.last?.time == k.time { unique[unique.count - 1] = k } else { unique.append(k) } }
        r.intensityKeyframes = unique
        return r
    }
}

extension ColorAdjustment {
    /// Everything after the basic correction, as the engine does it, for a colour 0…1: the Lumetri tone, match, the
    /// look (`lut`, the parsed table of `self.lut`, mixed by `intensity`), the creative section, curves, wheels,
    /// secondary. Sharpen and the vignette work on the picture, not one colour: the renderer does them.
    public func applyGrade(_ c: SIMD3<Double>, lut table: CubeLUT? = nil, intensity: Double? = nil) -> SIMD3<Double> {
        let grade = self.grade.active
        var out = grade.tone.isIdentity ? c : grade.tone.apply(c)
        if let match = grade.match { out = match.apply(out) }
        if let table, let lut {
            let k = intensity ?? lut.intensity
            out += (table.apply(out) - out) * min(max(k, 0), 1)
        }
        if !grade.creative.isIdentity { out = grade.creative.apply(out) }
        return grade.applyAfterLook(out)
    }
}
