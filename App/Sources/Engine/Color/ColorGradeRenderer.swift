import CoreImage
import EditorCore
import Foundation

/// After basic correction, follow ColorAdjustment.applyGrade in display space. Apply
/// spatial detail after all secondaries and finish with the vignette.
/// Safe from any thread.
enum ColorGradeRenderer {
    /// The space the grade works in: display colours, as colourists' tools and `.cube` files expect.
    static let gradeSpace = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()

    static func apply(_ image: CIImage, _ color: ColorAdjustment, sourceTime: Time,
                      keepHighlights: Bool = false) -> CIImage {
        // Compositor.adjust has already resolved the basic correction and cleared the
        // keys. A direct grade render still accepts the stored, animated adjustment.
        let grade = color.at(sourceTime).grade.active
        guard color.lut != nil || !grade.isIdentity else { return image }
        if keepHighlights {
            let showingMask = grade.secondaries.prefix(ColorGrade.maxSecondaries).contains(where: \.showMask)
            return HDRRenderer.gradeKeepingHighlights(image, showingMask: showingMask) {
                draw($0, grade: grade, lut: color.lut, sourceTime: sourceTime)
            }
        }
        return draw(image, grade: grade, lut: color.lut, sourceTime: sourceTime)
    }

    private static func draw(_ image: CIImage, grade: ColorGrade, lut: LUTReference?, sourceTime: Time) -> CIImage {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0, !extent.isInfinite else { return image }
        var out = image.matchedFromWorkingSpace(to: gradeSpace) ?? image

        let tone = grade.tone
        if !tone.isIdentity, let kernel = toneKernel {
            let weights = CIVector(x: tone.highlights * 0.25, y: tone.shadows * 0.25,
                                   z: tone.whites * 0.15, w: tone.blacks * 0.15)
            out = kernel.apply(extent: extent, arguments: [out, weights]) ?? out
        }
        if let match = grade.match, let cube = CubeCache.shared.cube(for: match) {
            out = cube.apply(to: out)
        }
        if let lut {
            let k = lut.intensity(at: sourceTime)
            if k > 0, let cube = LUTLibrary.shared.cube(for: lut) {
                let looked = cube.apply(to: out)
                out = k >= 1 ? looked : mix(out, looked, k)
            }
        }
        let look = grade.creative
        if look.vibrance != 0 || look.fadedFilm != 0 || look.shadowTintAmount != 0 || look.highlightTintAmount != 0,
           let kernel = creativeKernel {
            func tint(_ hue: Double, _ amount: Double) -> CIVector {
                // ColorWheel's chroma scale is 0.5, Creative's is 0.3.
                let rgb = ColorWheel(hue: hue, strength: amount).offsets * 0.6
                return CIVector(x: rgb.x, y: rgb.y, z: rgb.z)
            }
            let controls = CIVector(x: look.vibrance, y: look.fadedFilm, z: 1 + 0.5 * look.tintBalance)
            out = kernel.apply(extent: extent, arguments: [
                out, controls, tint(look.shadowTintHue, look.shadowTintAmount),
                tint(look.highlightTintHue, look.highlightTintAmount),
            ]) ?? out
        }
        if !grade.curves.isIdentity { out = curves(out, grade.curves) }
        if !grade.wheelsAreNeutral, let kernel = wheelsKernel {
            func v(_ w: ColorWheel) -> CIVector {
                CIVector(x: CGFloat(w.red), y: CGFloat(w.green), z: CGFloat(w.blue), w: CGFloat(w.luma))
            }
            out = kernel.apply(extent: out.extent, arguments: [out, v(grade.lift), v(grade.gamma), v(grade.gain)]) ?? out
        }
        // The previous correction changes the next key, including its blurred edges.
        // Stay in display space throughout the stack, retaining the source alpha.
        for key in grade.secondaries.prefix(ColorGrade.maxSecondaries) where !key.isIdentity {
            out = HSLSecondaryRenderer.apply(out, key)
        }
        if look.sharpen.isFinite, look.sharpen != 0, let kernel = detailKernel {
            let amount = min(max(look.sharpen, -1), 1)
            out = kernel.apply(extent: extent, roiCallback: { _, rect in rect.insetBy(dx: -1, dy: -1) },
                               arguments: [out.clampedToExtent(), amount]) ?? out
        }
        let vignette = grade.vignette
        if !vignette.isIdentity, let kernel = vignetteKernel {
            let roundness = min(max(vignette.roundness, -1), 1)
            let aspect = Double(extent.width / extent.height)
            let scale = 1 + (aspect - 1) * max(roundness, 0)
            let geometry = CIVector(x: extent.midX, y: extent.midY, z: 2 * CGFloat(scale) / extent.width,
                                    w: 2 / extent.height)
            let radius = 0.3 + 0.7 * vignette.midpoint
            let soft = max(0.01, vignette.feather) * 0.5
            let shape = CIVector(x: 2 * pow(4.0, max(-roundness, 0)), y: radius - soft,
                                 z: radius + soft, w: vignette.amount)
            out = kernel.apply(extent: extent, roiCallback: { _, rect in rect },
                               arguments: [out, geometry, shape]) ?? out
        }
        out = out.matchedToWorkingSpace(from: gradeSpace) ?? out
        return out.cropped(to: extent)
    }

    // MARK: Kernels

    private static let toneKernel = EffectRenderer.kernel("gradeTone") {
        try CIColorKernel(functionName: $0, fromMetalLibraryData: $1)
    }
    private static let creativeKernel = EffectRenderer.kernel("gradeCreative") {
        try CIColorKernel(functionName: $0, fromMetalLibraryData: $1)
    }
    private static let detailKernel = EffectRenderer.kernel("gradeDetail") {
        try CIKernel(functionName: $0, fromMetalLibraryData: $1)
    }
    private static let vignetteKernel = EffectRenderer.kernel("gradeVignette") {
        try CIKernel(functionName: $0, fromMetalLibraryData: $1)
    }
    private static let wheelsKernel: CIColorKernel? = EffectRenderer.library.flatMap {
        try? CIColorKernel(functionName: "gradeWheels", fromMetalLibraryData: $0)
    }
    private static let curvesKernel: CIKernel? = EffectRenderer.library.flatMap {
        try? CIKernel(functionName: "gradeCurves", fromMetalLibraryData: $0)
    }
    private static let mixKernel: CIColorKernel? = EffectRenderer.library.flatMap {
        try? CIColorKernel(functionName: "gradeMix", fromMetalLibraryData: $0)
    }

    /// Interpolate premultiplied pixels, including transparent areas
    /// where a translated shutter sample has no coverage.
    static func mix(_ a: CIImage, _ b: CIImage, _ t: Double, extent: CGRect? = nil) -> CIImage {
        if let kernel = mixKernel, let mixed = kernel.apply(extent: extent ?? a.extent, arguments: [a, b, t]) { return mixed }
        return dissolve(a, b, t, extent: extent)
    }

    /// Without the compiled kernel, still include the outer edge of
    /// both shutter samples regardless of the filter's input extent.
    static func dissolve(_ a: CIImage, _ b: CIImage, _ t: Double, extent: CGRect?) -> CIImage {
        func cover(_ image: CIImage) -> CIImage {
            guard let extent, image.extent != extent else { return image }
            return image.composited(over: CIImage(color: .clear).cropped(to: extent))
        }
        return cover(b).applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: cover(a), kCIInputTimeKey: 1 - t
        ])
    }

    private static func curves(_ image: CIImage, _ curves: ColorCurves) -> CIImage {
        guard let kernel = curvesKernel else { return image }
        let tables = CurveTables.shared.tables(for: curves)
        let channels = CIVector(x: curves.luma.isIdentity ? 0 : 1, y: curves.red.isIdentity ? 0 : 1,
                                z: curves.green.isIdentity ? 0 : 1, w: curves.blue.isIdentity ? 0 : 1)
        let hasHue = !curves.hueVsSaturation.isIdentity || !curves.hueVsHue.isIdentity || !curves.hueVsLuma.isIdentity
        let on = CIVector(x: hasHue ? 1 : 0, y: curves.lumaVsSaturation.isIdentity ? 0 : 1,
                          z: curves.saturationVsSaturation.isIdentity ? 0 : 1)
        let table = tables.tone.extent, ring = tables.hue.extent
        return kernel.apply(extent: image.extent, roiCallback: { index, rect in
            index == 0 ? rect : (index == 3 ? ring : table)
        }, arguments: [image, tables.tone, tables.levels, tables.hue, channels, on]) ?? image
    }
}

/// A colour cube ready for Core Image. Made once per look or colour match and kept (`LUTLibrary`, `CubeCache`), so
/// the table isn't rebuilt per frame. It also keeps one CIColorCube filter set up with the table: every frame of
/// every clip with this cube goes through it, so Core Image gets the very same filter and cube data each time
/// rather than a new filter handed 4 MB (a 64³ cube) per frame. A CIFilter isn't safe across threads and the
/// compositor draws on several, so the filter is only touched under a lock, and only to make the frame's recipe
/// (`outputImage`); the drawing itself happens later, outside it.
final class ColorCube: @unchecked Sendable {
    let side: Int
    let data: Data
    private let lock = NSLock()
    private let filter: CIFilter?

    init(side: Int, data: Data) {
        self.side = side
        self.data = data
        let filter = CIFilter(name: "CIColorCube")
        filter?.setValue(side, forKey: "inputCubeDimension")
        filter?.setValue(data, forKey: "inputCubeData")
        self.filter = filter
    }

    convenience init(_ lut: CubeLUT) {
        // Core Image's cube is limited in size (64 is safe on every device); a 65 table is sampled to 64.
        let side = lut.kind == .threeD ? min(lut.size, 64) : 64
        let floats = lut.colorCubeData(side: side)
        self.init(side: side, data: floats.withUnsafeBufferPointer { Data(buffer: $0) })
    }

    /// Applied to a picture already in the grade's space, so it is given no colour space of its own.
    func apply(to image: CIImage) -> CIImage {
        if let filter {
            let out: CIImage? = lock.withLock {
                filter.setValue(image, forKey: kCIInputImageKey)
                let out = filter.outputImage
                // The filter keeps no frame alive between uses.
                filter.setValue(nil, forKey: kCIInputImageKey)
                return out
            }
            if let out { return out }
        }
        return image.applyingFilter("CIColorCube", parameters: ["inputCubeDimension": side, "inputCubeData": data])
    }
}

/// Colour transfer is affine in strength. Keep its expensive Lab conversion in Double
/// and interpolate the grid before the same Float conversion as the original cube.
struct ColorMatchGrid {
    static let side = 33
    private let full: [SIMD3<Double>]

    init(_ match: ColorMatch) {
        var match = match
        match.strength = 1
        full = (0..<(Self.side * Self.side * Self.side)).map { match.apply(Self.input($0)) }
    }

    private static func input(_ i: Int) -> SIMD3<Double> {
        let n = side
        return SIMD3(Double(i % n), Double(i / n % n), Double(i / (n * n))) / Double(n - 1)
    }

    func data(strength: Double) -> Data {
        let t = min(max(strength, 0), 1)
        var data = Data(count: full.count * 4 * MemoryLayout<Float>.stride)
        data.withUnsafeMutableBytes { raw in
            let output = raw.bindMemory(to: Float.self)
            for i in full.indices {
                let rgb = Self.input(i)
                let value = rgb + (full[i] - rgb) * t
                output[4 * i] = Float(value.x)
                output[4 * i + 1] = Float(value.y)
                output[4 * i + 2] = Float(value.z)
                output[4 * i + 3] = 1
            }
        }
        return data
    }
}

final class CubeCache: @unchecked Sendable {
    static let shared = CubeCache()
    private let lock = NSLock()
    private var cubes: [ColorMatch: (cube: ColorCube, used: UInt64)] = [:]
    private var tick: UInt64 = 0
    private var lastGrid: (key: ColorMatch, grid: ColorMatchGrid)?

    // Called under lock. Keep a second layer's table hot while a strength drag on the
    // first layer generates dozens of cubes. Flushing all 16 also evicted its Lab grid.
    private func touch(_ match: ColorMatch) -> ColorCube? {
        guard let index = cubes.index(forKey: match) else { return nil }
        tick &+= 1
        cubes.values[index].used = tick
        return cubes.values[index].cube
    }

    func cube(for match: ColorMatch) -> ColorCube? {
        if let found = lock.withLock({ touch(match) }) { return found }
        var key = match
        key.strength = 1
        let cached = lock.withLock { lastGrid?.key == key ? lastGrid?.grid : nil }
        let grid = cached ?? ColorMatchGrid(key)
        let cube = ColorCube(side: ColorMatchGrid.side, data: grid.data(strength: match.strength))
        return lock.withLock {
            if let found = touch(match) { return found }
            lastGrid = (key, grid)
            if cubes.count >= 16, let oldest = cubes.min(by: { $0.value.used < $1.value.used }) {
                cubes.removeValue(forKey: oldest.key)
            }
            tick &+= 1
            cubes[match] = (cube, tick)
            return cube
        }
    }
}

/// The curves baked into three small tables (see ColorKernels.metal's gradeCurves).
final class CurveTables: @unchecked Sendable {
    static let shared = CurveTables()
    static let entries = 256
    struct Tables { let tone: CIImage; let levels: CIImage; let hue: CIImage }
    private let lock = NSLock()
    private var made: [ColorCurves: Tables] = [:]

    func tables(for curves: ColorCurves) -> Tables {
        if let found = lock.withLock({ made[curves] }) { return found }
        let n = CurveTables.entries
        func image(_ red: [Double], _ green: [Double], _ blue: [Double], wrapping: Bool = false) -> CIImage {
            let width = wrapping ? n + 1 : n
            let values = (0..<width).map { column -> SIMD4<Float> in
                let i = column == n ? 0 : column
                return SIMD4(Float(red[i]), Float(green[i]), Float(blue[i]), 1)
            }
            // No colour space: the numbers are read as they are.
            return CIImage(bitmapData: values.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: width * 16,
                           size: CGSize(width: width, height: 1), format: .RGBAf, colorSpace: nil)
        }
        let tables = Tables(
            tone: image(curves.red.baked(count: n), curves.green.baked(count: n), curves.blue.baked(count: n)),
            levels: image(curves.luma.baked(count: n), curves.lumaVsSaturation.baked(count: n),
                          curves.saturationVsSaturation.baked(count: n)),
            hue: image(curves.hueVsSaturation.baked(count: n), curves.hueVsHue.baked(count: n),
                       curves.hueVsLuma.baked(count: n), wrapping: true)
        )
        lock.withLock {
            if made.count >= 32 { made.removeAll() }
            made[curves] = tables
        }
        return tables
    }
}
