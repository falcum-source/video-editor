import Foundation

// A clip's colour as one colour function, and baked into a `.cube` table to use in another app (Lumetri's "Export
// .cube"). The basic correction works in linear light as the engines draw it (exposure as a gain, Core Image's colour
// controls, a white balance from temperature and tint); the grade (ColorGrade.swift) then works on display values.
// What works on the whole picture rather than one colour (sharpen, the vignette, a secondary's blurred key) can't
// be in a table and is left out.

extension ColorAdjustment {
    /// Rec. 709's curve undone: a stored value to linear light, extended (mirrored) below 0 and above 1.
    public static func toLinear(_ v: Double) -> Double {
        let a = abs(v)
        let l = a < 0.081 ? a / 4.5 : pow((a + 0.099) / 1.099, 1 / 0.45)
        return v < 0 ? -l : l
    }

    /// Linear light to Rec. 709's stored value, extended as `toLinear`.
    public static func toDisplay(_ l: Double) -> Double {
        let a = abs(l)
        let v = a < 0.018 ? a * 4.5 : 1.099 * pow(a, 0.45) - 0.099
        return l < 0 ? -v : v
    }

    /// The basic correction on a display colour: to linear light; exposure (×2^exposure); saturation and contrast as
    /// Core Image's colour controls (around 0.5, its own luma weights); the white balance (`whiteBalance`); back.
    public func applyBasic(_ c: SIMD3<Double>) -> SIMD3<Double> {
        var l = SIMD3(ColorAdjustment.toLinear(c.x), ColorAdjustment.toLinear(c.y), ColorAdjustment.toLinear(c.z))
        if exposure != 0 { l *= pow(2, exposure) }
        if contrast != 1 || saturation != 1 {
            let y = l.x * 0.2125 + l.y * 0.7154 + l.z * 0.0721
            l = (SIMD3(repeating: y) + (l - y) * saturation - 0.5) * contrast + 0.5
        }
        if temperature != 0 || tint != 0 {
            let m = ColorAdjustment.whiteBalance(temperature: temperature, tint: tint)
            l = SIMD3((m[0] * l).sum(), (m[1] * l).sum(), (m[2] * l).sum())
        }
        return SIMD3(ColorAdjustment.toDisplay(l.x), ColorAdjustment.toDisplay(l.y), ColorAdjustment.toDisplay(l.z))
    }

    /// The whole colour on one display colour: the basic correction, then the grade with the look (`table`, the
    /// parsed look of `lut`, mixed by `intensity`).
    public func colorFunction(_ c: SIMD3<Double>, lut table: CubeLUT? = nil, intensity: Double? = nil) -> SIMD3<Double> {
        applyGrade(applyBasic(c), lut: table, intensity: intensity)
    }

    /// The colour baked into a 3D table over 0…1 display colours (33 points a side is what most apps expect), each
    /// entry kept in 0…1. At `sourceTime`, animated numbers and the look's intensity are taken there. A look whose
    /// table isn't given (an imported file not read) is left out.
    public func exportedLUT(size: Int = 33, lut table: CubeLUT? = nil, at sourceTime: Time? = nil,
                            title: String? = nil) -> CubeLUT {
        let color = sourceTime.map { at($0) } ?? self
        let intensity = sourceTime.flatMap { t in lut.map { $0.intensity(at: t) } }
        return CubeLUT.generate(size: Swift.min(Swift.max(size, 2), CubeLUT.max3DSize), title: title) {
            let out = color.colorFunction($0, lut: table, intensity: intensity)
            return SIMD3(Swift.min(Swift.max(out.x, 0), 1), Swift.min(Swift.max(out.y, 0), 1), Swift.min(Swift.max(out.z, 0), 1))
        }
    }

    // MARK: White balance

    /// Robertson's isotemperature lines (mired, u, v, slope), as the DNG specification gives them.
    private static let robertson: [(Double, Double, Double, Double)] = [
        (0, 0.18006, 0.26352, -0.24341), (10, 0.18066, 0.26589, -0.25479), (20, 0.18133, 0.26846, -0.26876),
        (30, 0.18208, 0.27119, -0.28539), (40, 0.18293, 0.27407, -0.30470), (50, 0.18388, 0.27709, -0.32675),
        (60, 0.18494, 0.28021, -0.35156), (70, 0.18611, 0.28342, -0.37915), (80, 0.18740, 0.28668, -0.40955),
        (90, 0.18880, 0.28997, -0.44278), (100, 0.19032, 0.29326, -0.47888), (125, 0.19462, 0.30141, -0.58204),
        (150, 0.19962, 0.30921, -0.70471), (175, 0.20525, 0.31647, -0.84901), (200, 0.21142, 0.32312, -1.0182),
        (225, 0.21807, 0.32909, -1.2168), (250, 0.22511, 0.33439, -1.4512), (275, 0.23247, 0.33904, -1.7298),
        (300, 0.24010, 0.34308, -2.0637), (325, 0.24702, 0.34655, -2.4681), (350, 0.25591, 0.34951, -2.9641),
        (375, 0.26400, 0.35200, -3.5814), (400, 0.27218, 0.35407, -4.3633), (425, 0.28039, 0.35577, -5.3762),
        (450, 0.28863, 0.35714, -6.7262), (475, 0.29685, 0.35823, -8.5955), (500, 0.30505, 0.35907, -11.324),
        (525, 0.31320, 0.35968, -15.628), (550, 0.32129, 0.36011, -23.325), (575, 0.32931, 0.36038, -40.770),
        (600, 0.33724, 0.36051, -116.45),
    ]

    /// The chromaticity (x, y) of a white at a colour temperature (kelvin) and tint, as the DNG SDK works it out:
    /// along the Planckian locus, then the tint across it.
    static func whiteXY(kelvin: Double, tint: Double) -> (Double, Double) {
        let r = 1.0e6 / Swift.max(kelvin, 1000)
        let offset = tint * (1.0 / -3000.0)
        var i = 0
        while i < 29 && r >= robertson[i + 1].0 { i += 1 }
        let a = robertson[i], b = robertson[i + 1]
        let f = (b.0 - r) / (b.0 - a.0)
        var u = a.1 * f + b.1 * (1 - f), v = a.2 * f + b.2 * (1 - f)
        let len1 = (1 + a.3 * a.3).squareRoot(), len2 = (1 + b.3 * b.3).squareRoot()
        var uu = (1 / len1) * f + (1 / len2) * (1 - f), vv = (a.3 / len1) * f + (b.3 / len2) * (1 - f)
        let len3 = (uu * uu + vv * vv).squareRoot()
        uu /= len3; vv /= len3
        u += uu * offset; v += vv * offset
        let d = u - 4 * v + 2
        return (1.5 * u / d, v / d)
    }

    private typealias M3 = [SIMD3<Double>]
    private static func mul(_ a: M3, _ b: M3) -> M3 {
        (0..<3).map { i in SIMD3((0..<3).map { j in (0..<3).reduce(0) { $0 + a[i][$1] * b[$1][j] } }) }
    }
    private static let rgbToXYZ: M3 = [SIMD3(0.4124564, 0.3575761, 0.1804375), SIMD3(0.2126729, 0.7151522, 0.0721750),
                                      SIMD3(0.0193339, 0.1191920, 0.9503041)]
    private static let xyzToRGB: M3 = [SIMD3(3.2404542, -1.5371385, -0.4985314), SIMD3(-0.9692660, 1.8760108, 0.0415560),
                                      SIMD3(0.0556434, -0.2040259, 1.0572252)]
    private static let bradford: M3 = [SIMD3(0.8951, 0.2664, -0.1614), SIMD3(-0.7502, 1.7135, 0.0367), SIMD3(0.0389, -0.0685, 1.0296)]
    private static let bradfordInverse: M3 = [SIMD3(0.9869929, -0.1470543, 0.1599627), SIMD3(0.4323053, 0.5183603, 0.0492912),
                                             SIMD3(-0.0085287, 0.0400428, 0.9684867)]

    /// The white balance as rows of a matrix on linear Rec. 709: the picture is taken as lit by a white at
    /// 6500 + 3000 × temperature kelvin and tint 100 × tint, and adapted (Bradford) to a white at 6500 K. A bluer
    /// light assumed makes the result warmer, a greener one more magenta.
    public static func whiteBalance(temperature: Double, tint: Double) -> [SIMD3<Double>] {
        func cone(_ xy: (Double, Double)) -> SIMD3<Double> {
            let (x, y) = xy
            let v = SIMD3(x / y, 1, (1 - x - y) / y)
            return SIMD3((bradford[0] * v).sum(), (bradford[1] * v).sum(), (bradford[2] * v).sum())
        }
        let from = cone(whiteXY(kelvin: 6500 + 3000 * temperature, tint: 100 * tint))
        let to = cone(whiteXY(kelvin: 6500, tint: 0))
        let scale: M3 = [SIMD3(to.x / from.x, 0, 0), SIMD3(0, to.y / from.y, 0), SIMD3(0, 0, to.z / from.z)]
        return mul(xyzToRGB, mul(bradfordInverse, mul(scale, mul(bradford, rgbToXYZ))))
    }
}
