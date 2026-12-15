import CoreImage
import EditorCore
import Foundation

/// Draws everything in a clip's colour after the basic correction: colour match, creative look (mixed by its
/// intensity), curves, colour wheels and HSL secondary, in that order (ColorGrade.swift has the reference maths).
/// Safe from any thread.
enum ColorGradeRenderer {
    /// The space the grade works in: display colours, as colourists' tools and `.cube` files expect.
    static let gradeSpace = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()

    static func apply(_ image: CIImage, _ color: ColorAdjustment, sourceTime: Time) -> CIImage {
        guard !color.isBasicOnly else { return image }
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return image }
        let grade = color.grade
        var out = image.applyingFilter("CIWorkingSpaceToColorSpace", parameters: ["inputColorSpace": gradeSpace])

        if let match = grade.match, let cube = CubeCache.shared.cube(for: match) {
            out = cube.apply(to: out)
        }
        if let lut = color.lut {
            let k = lut.intensity(at: sourceTime)
            if k > 0.001, let cube = LUTLibrary.shared.cube(for: lut) {
                let looked = cube.apply(to: out)
                out = k >= 0.999 ? looked : mix(out, looked, k)
            }
        }
        if !grade.curves.isIdentity { out = curves(out, grade.curves) }
        if !grade.wheelsAreNeutral, let kernel = wheelsKernel {
            func v(_ w: ColorWheel) -> CIVector {
                CIVector(x: CGFloat(w.red), y: CGFloat(w.green), z: CGFloat(w.blue), w: CGFloat(w.luma))
            }
            out = kernel.apply(extent: out.extent, arguments: [out, v(grade.lift), v(grade.gamma), v(grade.gain)]) ?? out
        }
        if let s = grade.secondary, !s.isIdentity, let kernel = secondaryKernel {
            let turn = s.hueShift * .pi / 180
            out = kernel.apply(extent: out.extent, arguments: [
                out,
                CIVector(x: CGFloat(s.hue), y: CGFloat(s.hueRange), z: CGFloat(s.hueSoftness)),
                CIVector(x: CGFloat(s.saturationLow), y: CGFloat(s.saturationHigh), z: CGFloat(s.saturationSoftness)),
                CIVector(x: CGFloat(s.lumaLow), y: CGFloat(s.lumaHigh), z: CGFloat(s.lumaSoftness)),
                CIVector(x: CGFloat(cos(turn)), y: CGFloat(sin(turn))),
                CIVector(x: CGFloat(s.saturation), y: CGFloat(s.brightness)),
                CIVector(x: s.invert ? 1 : 0, y: s.showMask ? 1 : 0),
            ]) ?? out
        }
        out = out.applyingFilter("CIColorSpaceToWorkingSpace", parameters: ["inputColorSpace": gradeSpace])
        return out.cropped(to: extent)
    }

    // MARK: Kernels

    private static let wheelsKernel: CIColorKernel? = EffectRenderer.library.flatMap {
        try? CIColorKernel(functionName: "gradeWheels", fromMetalLibraryData: $0)
    }
    private static let curvesKernel: CIKernel? = EffectRenderer.library.flatMap {
        try? CIKernel(functionName: "gradeCurves", fromMetalLibraryData: $0)
    }
    private static let secondaryKernel: CIColorKernel? = EffectRenderer.library.flatMap {
        try? CIColorKernel(functionName: "gradeSecondary", fromMetalLibraryData: $0)
    }
    private static let mixKernel: CIColorKernel? = EffectRenderer.library.flatMap {
        try? CIColorKernel(functionName: "gradeMix", fromMetalLibraryData: $0)
    }

    static func mix(_ a: CIImage, _ b: CIImage, _ t: Double) -> CIImage {
        if let kernel = mixKernel, let mixed = kernel.apply(extent: a.extent, arguments: [a, b, t]) { return mixed }
        return b.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: a, kCIInputTimeKey: 1 - t])
    }

    private static func curves(_ image: CIImage, _ curves: ColorCurves) -> CIImage {
        guard let kernel = curvesKernel else { return image }
        let tables = CurveTables.shared.tables(for: curves)
        let table = CGRect(x: 0, y: 0, width: CurveTables.entries, height: 1)
        let on = CIVector(x: curves.luma.isIdentity ? 0 : 1,
                          y: curves.red.isIdentity && curves.green.isIdentity && curves.blue.isIdentity ? 0 : 1,
                          z: curves.hueVsSaturation.isIdentity ? 0 : 1)
        return kernel.apply(extent: image.extent, roiCallback: { index, rect in index == 0 ? rect : table },
                            arguments: [image, tables.tone, tables.extra, on]) ?? image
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

/// Cubes made from colour matches, kept while they are used (a slider drag makes many).
final class CubeCache: @unchecked Sendable {
    static let shared = CubeCache()
    private let lock = NSLock()
    private var cubes: [ColorMatch: ColorCube] = [:]

    func cube(for match: ColorMatch) -> ColorCube? {
        if let found = lock.withLock({ cubes[match] }) { return found }
        let cube = ColorCube(match.cube(size: 33))
        lock.withLock {
            if cubes.count >= 16 { cubes.removeAll() }
            cubes[match] = cube
        }
        return cube
    }
}

/// The curves baked into two small tables (see ColorKernels.metal's gradeCurves).
final class CurveTables: @unchecked Sendable {
    static let shared = CurveTables()
    static let entries = 256
    struct Tables { let tone: CIImage; let extra: CIImage }
    private let lock = NSLock()
    private var made: [ColorCurves: Tables] = [:]

    func tables(for curves: ColorCurves) -> Tables {
        if let found = lock.withLock({ made[curves] }) { return found }
        let n = CurveTables.entries
        let r = curves.red.baked(count: n), g = curves.green.baked(count: n), b = curves.blue.baked(count: n)
        let luma = curves.luma.baked(count: n), hue = curves.hueVsSaturation.baked(count: n)
        var tone = [Float](), extra = [Float]()
        tone.reserveCapacity(n * 4); extra.reserveCapacity(n * 4)
        for i in 0..<n {
            tone += [Float(r[i]), Float(g[i]), Float(b[i]), 1]
            extra += [Float(luma[i]), Float(hue[i]), 0, 1]
        }
        func image(_ values: [Float]) -> CIImage {
            // No colour space: the numbers are read as they are.
            CIImage(bitmapData: values.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: n * 16,
                    size: CGSize(width: n, height: 1), format: .RGBAf, colorSpace: nil)
        }
        let tables = Tables(tone: image(tone), extra: image(extra))
        lock.withLock {
            if made.count >= 32 { made.removeAll() }
            made[curves] = tables
        }
        return tables
    }
}
