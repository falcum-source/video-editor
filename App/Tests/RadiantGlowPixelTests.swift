import CoreImage
import EditorCore
import XCTest
@testable import Editor

/// Render through the actual ordered effect stack and default.metallib.
/// Use half-float intermediates as in HDR Program, and read linear floats
/// so display gamut, 8-bit clipping and device profiles can't hide errors.
final class RadiantGlowPixelTests: XCTestCase {
    private typealias Pixel = SIMD4<Float>
    private let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(),
                                               .workingFormat: NSNumber(value: CIFormat.RGBAh.rawValue),
                                               .cacheIntermediates: false])

    private func glow(_ overrides: [String: Double] = [:]) -> Effect {
        var effect = Effect(kind: .radiantGlow)
        let values = ["threshold": 0.0, "smoothness": 0, "radius": 64, "falloff": 0.5, "quality": 12]
            .merging(overrides) { _, new in new }
        for (key, value) in values {
            XCTAssertNotNil(effect.parameters[key], key)
            effect.parameters[key]?.value = value
        }
        return effect
    }

    private func render(_ image: CIImage, _ effects: [Effect], at time: Time = .zero, scale: CGFloat = 1) -> CIImage {
        let result = EffectRenderer.apply(effects, to: image, .init(pixelScale: scale, sourceTime: time))
        XCTAssertEqual(result.extent, image.extent)
        return result
    }

    /// Premultiplied input, including HDR values above alpha.
    private func image(_ pixel: Pixel, width: Int = 65, height: Int = 33, stripe: Range<Int>? = nil) -> CIImage {
        var pixels = [Pixel](repeating: pixel, count: width * height)
        if let stripe {
            for i in pixels.indices where !stripe.contains(i % width) { pixels[i] = .zero }
        }
        let bytes = pixels.withUnsafeBytes { Data($0) }
        return CIImage(bitmapData: bytes, bytesPerRow: width * 16, size: CGSize(width: width, height: height),
                       format: .RGBAf, colorSpace: nil)
    }

    /// Read a tile at an arbitrary place, rather than always evaluating
    /// the full image and accidentally hiding a bad kernel ROI.
    private func sample(_ image: CIImage, x: Int = 16, y: Int = 12) -> Pixel {
        let rect = CGRect(x: image.extent.minX + CGFloat(x), y: image.extent.minY + CGFloat(y), width: 1, height: 1)
        var result = Pixel(repeating: .nan)
        context.render(image, toBitmap: &result, rowBytes: 16, bounds: rect, format: .RGBAf, colorSpace: nil)
        return result
    }

    private func check(_ actual: Pixel, _ expected: Pixel, accuracy: Float = 0.005,
                       file: StaticString = #filePath, line: UInt = #line) {
        for c in 0..<4 {
            XCTAssertEqual(actual[c], expected[c], accuracy: accuracy, "Channel \(c)", file: file, line: line)
        }
    }

    func testPremultipliedThresholdAddScreenGlowOnlyAndHDR() {
        XCTAssertTrue(RadiantGlowRenderer.available)
        // Straight peak 0.75, threshold 0.5. Exactly 1/3 of each
        // premultiplied component contributes to the glow.
        let translucent = image([0.375, 0.1875, 0.0625, 0.5])
        check(sample(render(translucent, [glow(["threshold": 0.5])])),
              [0.5, 0.25, 0.08333, 0.5])
        check(sample(render(translucent, [glow(["threshold": 0.5, "blend": 1])])),
              [0.453125, 0.23828, 0.08203, 0.5])
        check(sample(render(translucent, [glow(["threshold": 0.5, "glowOnly": 1])])),
              [0.125, 0.0625, 0.02083, 1])
        let hdr = image([2, 0.25, 0, 1])
        check(sample(render(hdr, [glow(["threshold": 1])])), [3, 0.375, 0, 1], accuracy: 0.012)
        check(sample(render(hdr, [glow(["threshold": 1, "blend": 1])])), [2, 0.34375, 0, 1])
        check(sample(render(image(.zero), [glow()])), .zero)
    }

    func testGradedGlowAndTranslucentSDRTitleKeepHighlightsThroughHDRTransfer() throws {
        let hdr = CIContext(options: [.workingColorSpace: HDRRenderer.linear2020,
                                      .workingFormat: NSNumber(value: CIFormat.RGBAh.rawValue)])
        let width = 256, height = 128
        // A uniform 406-nit source with a 203-nit glow. The monochrome
        // look leaves white alone and must carry the extra 406 nits.
        let source = image([2, 2, 2, 1], width: width, height: height)
        let bright = render(source, [glow(["threshold": 1])])
        let look = ColorAdjustment(lut: .builtIn(.blackAndWhite, intensity: 1))
        let graded = Compositor.adjust(bright, look, keepHighlights: true)
        let title = TitleContent(text: "HDR", size: 0.3)
        let state = TitleFrameState(opacity: 0.5, words: [TitleWordState()])
        let letters = try XCTUnwrap(TitleRenderer().image(title, size: source.extent.size, state: state))
        let composite = letters.composited(over: graded)

        // Inside a solid glyph 50% reference white over 609 nits gives
        // 406 nits. Outside stays at 609. Check HLG and ST 2084 against
        // absolute signal values without assuming a particular font raster.
        let cases: [(TransferFunction, Float, Float)] = [(.hlg, 0.860734, 0.923854), (.pq, 0.654176, 0.697907)]
        for (transfer, glyph, background) in cases {
            let encoded = HDRRenderer.encode(composite, transfer)
            var pixels = [Pixel](repeating: .zero, count: width * height)
            pixels.withUnsafeMutableBytes { buffer in
                hdr.render(encoded, toBitmap: buffer.baseAddress!, rowBytes: width * MemoryLayout<Pixel>.stride,
                           bounds: source.extent, format: .RGBAf, colorSpace: nil)
            }
            for channel in 0..<3 {
                let values = pixels.map { $0[channel] }
                XCTAssertEqual(try XCTUnwrap(values.min()), glyph, accuracy: 0.005)
                XCTAssertEqual(try XCTUnwrap(values.max()), background, accuracy: 0.005)
            }
        }
    }

    func testKneeTintSaturationLuminanceAndSourceClock() {
        let red = image([0.5, 0, 0, 1])
        func only(_ parameters: [String: Double]) -> Pixel {
            sample(render(red, [glow(parameters.merging(["glowOnly": 1]) { _, new in new })]))
        }
        check(only(["threshold": 0.5]), [0, 0, 0, 1])
        check(only(["threshold": 0.5, "smoothness": 0.5]), [0.0625, 0, 0, 1])
        check(only(["luminanceOnly": 1, "threshold": 0.2]), [0, 0, 0, 1])
        check(only(["luminanceOnly": 1]), [0.1063, 0.1063, 0.1063, 1])
        check(only(["saturation": 0]), [0.1063, 0.1063, 0.1063, 1])
        check(only(["tintHue": 120, "tintAmount": 1]), [0, 0.14863, 0, 1])
        var keyed = glow(["glowOnly": 1])
        let later = Time(seconds: 2)
        keyed.parameters["exposure"]?.keyframes = [Keyframe(time: .zero, value: -1), Keyframe(time: later, value: 1)]
        check(sample(render(red, [keyed])), [0.25, 0, 0, 1])
        check(sample(render(red, [keyed], at: later)), [1, 0, 0, 1])
    }

    func testSRGBPixelsAreThresholdedAfterLinearConversion() throws {
        let input = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let linear = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let managed = CIContext(options: [.workingColorSpace: linear, .cacheIntermediates: false])
        // Code 128 is 0.216 linear (below threshold), 192 is 0.527.
        for (code, expected) in [(UInt8(128), Float(0)), (192, 0.277)] {
            let bytes = Data(Array(repeating: [code, code, code, 255], count: 32 * 32).joined())
            let source = CIImage(bitmapData: bytes, bytesPerRow: 128, size: CGSize(width: 32, height: 32),
                                 format: .RGBA8, colorSpace: input)
            let result = render(source, [glow(["threshold": 0.25, "glowOnly": 1])])
            var pixel = Pixel.zero
            managed.render(result, toBitmap: &pixel, rowBytes: 16, bounds: CGRect(x: 8, y: 8, width: 1, height: 1),
                           format: .RGBAf, colorSpace: linear)
            check(pixel, [expected, expected, expected, 1], accuracy: 0.008)
        }
    }

    func testOddTranslatedStripeQualityAndChromaticTileReads() {
        // A vertical white stripe has constant rows. Folding the 13 taps
        // onto X gives [1,2,2,2,1]/8, then [1,2,1]/4 going back up.
        // Reference values evaluated independently in double precision,
        // with floor-halved widths 128, 64, 32, 16, 8, 4.
        let stripe = image([1, 1, 1, 1], width: 257, height: 129, stripe: 190..<197)
        let shift = stripe.transformed(by: CGAffineTransform(translationX: -71, y: 39))
        let fine = glow(["glowOnly": 1])
        check(sample(render(stripe, [fine]), x: 193), [0.6882, 0.6882, 0.6882, 1], accuracy: 0.012)
        check(sample(render(shift, [fine]), x: 193), [0.6882, 0.6882, 0.6882, 1], accuracy: 0.012)
        let coarse = glow(["quality": 4, "glowOnly": 1])
        check(sample(render(shift, [coarse]), x: 193), [0.1964, 0.1964, 0.1964, 1], accuracy: 0.01)
        let fringe = render(shift, [glow(["chromatic": 1, "glowOnly": 1])])
        check(sample(fringe, x: 188), [0.0784, 0.2234, 0.6060, 1], accuracy: 0.014)
        check(sample(fringe, x: 197), [0.6794, 0.3373, 0.0875, 1], accuracy: 0.014)
        // Same optical radius at half the input pixel density.
        let rescaled = render(shift, [glow(["radius": 128, "glowOnly": 1])], scale: 0.5)
        check(sample(rescaled, x: 193), sample(render(shift, [fine]), x: 193))
    }

    func testMinimumSizeAndDeepStackKeepEnergyAtTheTileBoundary() {
        // A deep two-effect graph exercises repeated pyramid inputs without
        // fragile GPU timing assertions or an on-device full-size readback.
        let light = glow(["radius": 1000, "quality": 12, "falloff": 0])
        let pixel: Pixel = [0.0625, 0.125, 0.25, 0.5]
        let single = image(pixel, width: 1, height: 1)
        check(sample(render(single, [light]), x: 0, y: 0), [0.125, 0.25, 0.5, 0.5])
        let full = single.clampedToExtent().cropped(to: CGRect(x: 0, y: 0, width: 1025, height: 513))
        let stack = render(full, [light, glow(["radius": 512, "glowOnly": 1])])
        check(sample(stack, x: 1024, y: 512), [0.125, 0.25, 0.5, 1], accuracy: 0.009)
    }

    func testClampedEdgeHaloAlphaAndCropOrder() {
        let stripe = image([1, 1, 1, 1], width: 257, height: 129, stripe: 0..<7)
        let light = render(stripe, [glow()])
        check(sample(light, x: 0), [1.8332, 1.8332, 1.8332, 1], accuracy: 0.012)
        check(sample(light, x: 7), Pixel(repeating: 0.3951), accuracy: 0.01)
        check(sample(light, x: 256), .zero)
        let white = image([1, 1, 1, 1], width: 128, height: 64)
        var crop = Effect(kind: .crop)
        crop.parameters["left"]?.value = 0.5
        crop.parameters["feather"]?.value = 0
        let glowAfterCrop = sample(render(white, [crop, glow()]), x: 62)
        XCTAssertGreaterThan(glowAfterCrop.x, 0.05)
        XCTAssertEqual(glowAfterCrop.x, glowAfterCrop.w, accuracy: 0.005)
        check(sample(render(white, [glow(), crop]), x: 62), .zero)
        var bypass = glow()
        bypass.enabled = false
        XCTAssertTrue(render(white, [bypass]) === white)
    }
}
