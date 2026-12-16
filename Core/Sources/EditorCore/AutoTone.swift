import Foundation

// Lumetri's "Auto" in the Basic correction: from a frame's statistics, values for exposure, contrast, whites,
// blacks, temperature and tint. The rule is plain numbers in, numbers out (no pictures), so both cores give the
// same answer for the same frame; the app measures the frame (`FrameColorStats.measure`) and applies the result
// with `applyAutoTone`, one undo step.

/// What Auto needs to know about a frame (display colours 0…1).
public struct FrameColorStats: Hashable, Codable, Sendable {
    /// How many pixels have each luma, 0…1 in equal bins (256 when measured).
    public var lumaHistogram: [Double]
    /// The average colour of the shadows (luma below ⅓), the midtones and the highlights (above ⅔); a zone with no
    /// pixels is the grey in its middle.
    public var shadows: SIMD3<Double>
    public var midtones: SIMD3<Double>
    public var highlights: SIMD3<Double>

    public init(lumaHistogram: [Double], shadows: SIMD3<Double>, midtones: SIMD3<Double>, highlights: SIMD3<Double>) {
        self.lumaHistogram = lumaHistogram; self.shadows = shadows; self.midtones = midtones; self.highlights = highlights
    }

    public static let bins = 256

    /// Measures colours (each red, green, blue 0…1; others are clamped, ones that aren't numbers skipped).
    public static func measure(_ colors: [SIMD3<Double>]) -> FrameColorStats {
        var histogram = [Double](repeating: 0, count: bins)
        var sums = [SIMD3<Double>](repeating: .zero, count: 3), counts = [0.0, 0.0, 0.0]
        for raw in colors where raw.x.isFinite && raw.y.isFinite && raw.z.isFinite {
            let c = SIMD3(min(max(raw.x, 0), 1), min(max(raw.y, 0), 1), min(max(raw.z, 0), 1))
            let y = EditorCore.luma(c)
            histogram[Swift.min(bins - 1, Int(y * Double(bins)))] += 1
            let zone = y < 1.0 / 3 ? 0 : y <= 2.0 / 3 ? 1 : 2
            sums[zone] += c; counts[zone] += 1
        }
        let middles = [1.0 / 6, 0.5, 5.0 / 6]
        let average = (0..<3).map { counts[$0] > 0 ? sums[$0] / counts[$0] : SIMD3(repeating: middles[$0]) }
        return FrameColorStats(lumaHistogram: histogram, shadows: average[0], midtones: average[1], highlights: average[2])
    }

    /// The luma below which `share` of the pixels are (0…1), in the middle of the bin it falls in; nil when the
    /// histogram is empty.
    public func luma(atShare share: Double) -> Double? {
        let total = lumaHistogram.reduce(0) { $0 + Swift.max($1.isFinite ? $1 : 0, 0) }
        guard total > 0, !lumaHistogram.isEmpty else { return nil }
        let want = Swift.min(Swift.max(share, 0), 1) * total
        var seen = 0.0
        for (i, n) in lumaHistogram.enumerated() {
            seen += Swift.max(n.isFinite ? n : 0, 0)
            if seen >= want, seen > 0 { return (Double(i) + 0.5) / Double(lumaHistogram.count) }
        }
        return (Double(lumaHistogram.count) - 0.5) / Double(lumaHistogram.count)
    }
}

/// The basic values Auto suggests; each 0 (or contrast 1) when the frame needs no change there.
public struct AutoTone: Hashable, Codable, Sendable {
    public var exposure: Double
    public var contrast: Double
    public var whites: Double
    public var blacks: Double
    public var temperature: Double
    public var tint: Double

    public init(exposure: Double = 0, contrast: Double = 1, whites: Double = 0, blacks: Double = 0,
                temperature: Double = 0, tint: Double = 0) {
        self.exposure = exposure; self.contrast = contrast; self.whites = whites; self.blacks = blacks
        self.temperature = temperature; self.tint = tint
    }
    public static let none = AutoTone()

    /// The rule:
    /// - exposure brings the median luma to `midtone` (about 2.2 stops of display value per doubling of light),
    ///   never pushing the brightest 0.5 % past 0.98, within ±2 stops;
    /// - whites put the brightest 0.5 % at 0.95 and blacks the darkest 0.5 % at 0.03 (after the exposure; only when
    ///   there are real highlights or shadows to move);
    /// - contrast opens or closes the middle 80 % of tones towards a spread of 0.6, 0.7…1.4;
    /// - temperature and tint make the midtones and highlights grey on average (grey world), unless the frame is
    ///   strongly coloured on purpose (a sunset, a neon street).
    /// Changes too small to see are left at no change.
    public static func suggest(_ stats: FrameColorStats, midtone: Double = 0.42) -> AutoTone {
        guard let median = stats.luma(atShare: 0.5), let black = stats.luma(atShare: 0.005),
              let white = stats.luma(atShare: 0.995), let low = stats.luma(atShare: 0.1),
              let high = stats.luma(atShare: 0.9) else { return .none }
        var out = AutoTone()
        var ev = median > 0.01 ? 2.2 * log2(midtone / median) : 0
        if white > 0.01 { ev = Swift.min(ev, 2.2 * log2(0.98 / white)) }
        ev = Swift.min(Swift.max(ev, -2), 2)
        out.exposure = Swift.abs(ev) < 0.05 ? 0 : ev
        let scale = pow(2, out.exposure / 2.2)

        let w = white * scale, b = black * scale
        if w > 0.5 { out.whites = small(Swift.min(Swift.max((0.95 - w) / 0.15, -1), 1), 0.05) }
        if b < 0.5 { out.blacks = small(Swift.min(Swift.max((0.03 - b) / 0.15, -1), 1), 0.05) }

        let spread = (high - low) * scale
        out.contrast = 1 + small(Swift.min(Swift.max((0.6 - spread) * 0.8, -0.3), 0.4), 0.03)

        let average = (stats.midtones + stats.highlights) / 2
        let (_, s, _) = hsvTriple(average)
        if s < 0.35 {
            out.temperature = small(Swift.min(Swift.max((average.z - average.x) * 2.5, -1), 1), 0.03)
            out.tint = small(Swift.min(Swift.max((average.y - (average.x + average.z) / 2) * 3, -1), 1), 0.03)
        }
        return out
    }

    private static func small(_ v: Double, _ below: Double) -> Double { Swift.abs(v) < below ? 0 : v }
    private static func hsvTriple(_ c: SIMD3<Double>) -> (Double, Double, Double) { let h = hsvOf(c); return (h.h, h.s, h.v) }
}

extension Project {
    /// Applies what Auto suggests to a clip's basic correction and tone (whites, blacks), each kept in range. An
    /// animated number gets a keyframe at `time` (a timeline time inside the clip); the others are set.
    public mutating func applyAutoTone(_ tone: AutoTone, to clipID: UUID, at time: Time?) throws {
        let values: [(ColorParameter, Double)] = [(.exposure, tone.exposure), (.contrast, tone.contrast),
                                                  (.temperature, tone.temperature), (.tint, tone.tint),
                                                  (.whites, tone.whites), (.blacks, tone.blacks)]
        for (p, v) in values { try setColorValue(p, v, of: clipID, at: time) }
    }
}
