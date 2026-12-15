import Foundation

/// A small 8-bit picture to analyse (a frame shrunk on the graphics chip first): 4 bytes a pixel.
public struct FramePixels: Sendable {
    public enum Layout: Sendable { case rgba, bgra }
    public var width: Int
    public var height: Int
    public var bytesPerRow: Int
    public var layout: Layout
    public var bytes: [UInt8]

    public init(width: Int, height: Int, bytesPerRow: Int? = nil, layout: Layout = .rgba, bytes: [UInt8]) {
        self.width = width; self.height = height; self.bytesPerRow = bytesPerRow ?? width * 4
        self.layout = layout; self.bytes = bytes
    }

    /// Every pixel's red, green and blue (0…255), row by row from the top.
    @inline(__always)
    func forEachPixel(_ body: (_ x: Int, _ y: Int, _ r: Int, _ g: Int, _ b: Int) -> Void) {
        guard width > 0, height > 0, bytes.count >= (height - 1) * bytesPerRow + width * 4 else { return }
        let ri = layout == .rgba ? 0 : 2, bi = layout == .rgba ? 2 : 0
        bytes.withUnsafeBufferPointer { p in
            for y in 0..<height {
                var i = y * bytesPerRow
                for x in 0..<width {
                    body(x, y, Int(p[i + ri]), Int(p[i + 1]), Int(p[i + bi]))
                    i += 4
                }
            }
        }
    }
}

/// The scopes a colour panel can show.
public enum ScopeKind: String, CaseIterable, Codable, Sendable {
    case waveform, parade, vectorscope, histogram

    public var title: String {
        switch self {
        case .waveform: return "Waveform"
        case .parade: return "RGB parade"
        case .vectorscope: return "Vectorscope"
        case .histogram: return "Histogram"
        }
    }
}

/// Counts on a grid: `width` × `height` cells, row 0 at the top.
public struct ScopeGrid: Hashable, Sendable {
    public let width: Int
    public let height: Int
    public var counts: [UInt32]

    public init(width: Int, height: Int) {
        self.width = width; self.height = height
        counts = Array(repeating: 0, count: width * height)
    }

    @inline(__always) mutating func add(_ x: Int, _ y: Int) { counts[y * width + x] &+= 1 }

    /// 0…1 per cell for drawing: brighter where more pixels land, on a curve so a few pixels still show.
    public func intensities(gain: Double = 1) -> [Float] {
        let top = Double(counts.max() ?? 0)
        guard top > 0 else { return Array(repeating: 0, count: counts.count) }
        // Scaled against a high share of the peak, so one very full cell doesn't darken everything else.
        let scale = 1 / log(1 + top * 0.25)
        return counts.map { c in c == 0 ? 0 : Float(min(1, log(1 + Double(c)) * scale * gain)) }
    }
}

/// How many pixels have each value, 0…255.
public struct ScopeHistogram: Hashable, Sendable {
    public var red = [UInt32](repeating: 0, count: 256)
    public var green = [UInt32](repeating: 0, count: 256)
    public var blue = [UInt32](repeating: 0, count: 256)
    public var luma = [UInt32](repeating: 0, count: 256)
    public init() {}
}

/// What the scopes show for one frame.
public struct ScopeAnalysis: Hashable, Sendable {
    /// Luma per column: x across the frame, y the level (top 100 %, bottom 0 %).
    public var waveform: ScopeGrid?
    /// Red, green and blue each as a waveform (drawn side by side).
    public var parade: [ScopeGrid]?
    /// Chroma: x is Cb (blue − luma), y is Cr (red − luma), up; the centre is grey. Rec. 709.
    public var vectorscope: ScopeGrid?
    public var histogram: ScopeHistogram?

    public init() {}

    /// Analyses a (small) frame. `levels`: rows of the waveforms; `vectorSize`: sides of the vectorscope.
    public static func analyse(_ pixels: FramePixels, kinds: Set<ScopeKind>, levels: Int = 128,
                               vectorSize: Int = 128) -> ScopeAnalysis {
        var out = ScopeAnalysis()
        let w = pixels.width, top = max(2, levels) - 1, side = max(8, vectorSize)
        let wantsWave = kinds.contains(.waveform), wantsParade = kinds.contains(.parade)
        let wantsVector = kinds.contains(.vectorscope), wantsHistogram = kinds.contains(.histogram)
        var wave = ScopeGrid(width: wantsWave ? w : 0, height: wantsWave ? top + 1 : 0)
        var pr = ScopeGrid(width: wantsParade ? w : 0, height: wantsParade ? top + 1 : 0)
        var pg = pr, pb = pr
        var vector = ScopeGrid(width: wantsVector ? side : 0, height: wantsVector ? side : 0)
        var histogram = ScopeHistogram()
        // Levels and Rec. 709 luma per 8-bit value, worked out once.
        let level = (0..<256).map { top - ($0 * top + 127) / 255 }
        let half = Double(side - 1) / 2
        pixels.forEachPixel { x, _, r, g, b in
            let y = (2126 * r + 7152 * g + 722 * b + 5000) / 10000
            if wantsWave { wave.add(x, level[y]) }
            if wantsParade { pr.add(x, level[r]); pg.add(x, level[g]); pb.add(x, level[b]) }
            if wantsVector {
                let yf = Double(y) / 255
                // Cb, Cr in −0.5…0.5 (Rec. 709).
                let cb = (Double(b) / 255 - yf) / 1.8556, cr = (Double(r) / 255 - yf) / 1.5748
                let vx = Int((half + cb * 2 * half).rounded()), vy = Int((half - cr * 2 * half).rounded())
                vector.add(min(max(vx, 0), side - 1), min(max(vy, 0), side - 1))
            }
            if wantsHistogram {
                histogram.red[r] &+= 1; histogram.green[g] &+= 1; histogram.blue[b] &+= 1; histogram.luma[y] &+= 1
            }
        }
        if wantsWave { out.waveform = wave }
        if wantsParade { out.parade = [pr, pg, pb] }
        if wantsVector { out.vectorscope = vector }
        if wantsHistogram { out.histogram = histogram }
        return out
    }

    /// Where a fully saturated colour (red, yellow, green, cyan, blue, magenta at 75 %, the usual targets) lands
    /// on a vectorscope of this side, for drawing its boxes.
    public static func vectorTarget(_ rgb: SIMD3<Double>, side: Int = 128) -> (x: Double, y: Double) {
        let y = luma(rgb), half = Double(side - 1) / 2
        let cb = (rgb.z - y) / 1.8556, cr = (rgb.x - y) / 1.5748
        return (half + cb * 2 * half, half - cr * 2 * half)
    }
}

// MARK: - Auto colour

/// What "Auto" found in a frame and the correction it suggests.
public struct AutoColorResult: Hashable, Sendable {
    /// Stops of exposure to add (the basic correction's `exposure`).
    public var exposure: Double
    /// Gain that makes the brightest areas neutral.
    public var gain: ColorWheel
    /// Lift that makes the darkest areas neutral.
    public var lift: ColorWheel
    /// Average colour of the brightest and darkest areas, and the median luma, as measured (0…1).
    public var highlights: SIMD3<Double>
    public var shadows: SIMD3<Double>
    public var medianLuma: Double
}

public enum ColorAnalysis {
    /// The Lab mean and standard deviation of a frame (for "Match to").
    public static func labStats(_ pixels: FramePixels) -> LabStats {
        var sum = SIMD3<Double>(), squares = SIMD3<Double>(), n = 0.0
        // Lab of every 8-bit value would need 16 M entries; a small frame is quick to convert directly.
        pixels.forEachPixel { _, _, r, g, b in
            let lab = Lab.from(SIMD3(Double(r), Double(g), Double(b)) / 255)
            sum += lab; squares += lab * lab; n += 1
        }
        guard n > 0 else { return LabStats(mean: SIMD3(50, 0, 0), deviation: SIMD3(repeating: 1)) }
        let mean = sum / n
        let variance = (squares / n - mean * mean).clamped(lowerBound: .init(repeating: 0), upperBound: .init(repeating: .infinity))
        return LabStats(mean: mean, deviation: SIMD3(variance.x.squareRoot(), variance.y.squareRoot(), variance.z.squareRoot()))
    }

    /// The match that moves a frame like `source` towards `reference`.
    public static func match(source: FramePixels, reference: FramePixels, strength: Double = 1) -> ColorMatch {
        ColorMatch(source: labStats(source), target: labStats(reference), strength: strength)
    }

    /// "Auto": exposure from the median luma (towards `targetMidtone`, without pushing the highlights past white),
    /// white balance from the average of the brightest `share` of pixels (made neutral with gain) and black balance
    /// from the darkest (made neutral with lift). Pixels clipped in any channel don't count as highlights.
    public static func auto(_ pixels: FramePixels, share: Double = 0.02, targetMidtone: Double = 0.42) -> AutoColorResult {
        var bins = [Int](repeating: 0, count: 256)
        var count = 0
        pixels.forEachPixel { _, _, r, g, b in
            bins[(2126 * r + 7152 * g + 722 * b + 5000) / 10000] += 1
            count += 1
        }
        guard count > 0 else {
            return AutoColorResult(exposure: 0, gain: .neutral, lift: .neutral, highlights: SIMD3(repeating: 1),
                                   shadows: SIMD3(repeating: 0), medianLuma: 0.5)
        }
        let want = max(1, Int(Double(count) * min(max(share, 0.001), 0.5)))
        func level(from start: Int, step: Int, reaching n: Int) -> Int {
            var seen = 0, i = start
            while i >= 0, i < 256 {
                seen += bins[i]
                if seen >= n { return i }
                i += step
            }
            return min(max(i - step, 0), 255)
        }
        let darkLimit = level(from: 0, step: 1, reaching: want)
        let brightLimit = level(from: 255, step: -1, reaching: want)
        let medianLevel = level(from: 0, step: 1, reaching: (count + 1) / 2)

        var bright = SIMD3<Double>(), brightN = 0.0, dark = SIMD3<Double>(), darkN = 0.0
        pixels.forEachPixel { _, _, r, g, b in
            let y = (2126 * r + 7152 * g + 722 * b + 5000) / 10000
            let c = SIMD3(Double(r), Double(g), Double(b)) / 255
            if y >= brightLimit, max(r, g, b) < 250 { bright += c; brightN += 1 }
            if y <= darkLimit { dark += c; darkN += 1 }
        }
        let highlights = brightN > 0 ? bright / brightN : SIMD3(repeating: Double(brightLimit) / 255)
        let shadows = darkN > 0 ? dark / darkN : SIMD3(repeating: Double(darkLimit) / 255)
        let median = Double(medianLevel) / 255

        // Exposure works on linear light: about 2.2 stops of display value per doubling.
        var ev = median > 0.01 ? 2.2 * log2(targetMidtone / median) : 0
        let brightY = luma(highlights)
        if brightY > 0.01 { ev = min(ev, 2.2 * log2(0.97 / brightY)) }
        ev = min(max(ev, -2), 2)
        // A small change isn't worth making.
        if abs(ev) < 0.05 { ev = 0 }
        let scale = pow(2, ev / 2.2)

        var gain = ColorWheel.neutral
        let h = highlights * scale
        let hy = luma(h)
        // Only highlights bright and close enough to grey are taken as white (not a red wall).
        if hy > 0.25, hsvOf(h).s < 0.35 {
            let g = (SIMD3(repeating: hy) / h.clamped(lowerBound: .init(repeating: 0.01), upperBound: .init(repeating: 10))) - 1
            let limited = g.clamped(lowerBound: .init(repeating: -0.3), upperBound: .init(repeating: 0.3))
            gain = ColorWheel(red: limited.x, green: limited.y, blue: limited.z)
        }
        var lift = ColorWheel.neutral
        let d = shadows * scale * (SIMD3(repeating: 1) + gain.offsets)
        let dy = luma(d)
        if dy < 0.25, hsvOf(d).s < 0.6 {
            var l = SIMD3<Double>()
            for i in 0..<3 { l[i] = d[i] < 1 ? (dy - d[i]) / (1 - d[i]) : 0 }
            let limited = l.clamped(lowerBound: .init(repeating: -0.1), upperBound: .init(repeating: 0.1))
            lift = ColorWheel(red: limited.x, green: limited.y, blue: limited.z)
        }
        return AutoColorResult(exposure: ev, gain: gain, lift: lift, highlights: highlights, shadows: shadows,
                               medianLuma: median)
    }
}
