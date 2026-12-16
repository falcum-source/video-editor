import CoreImage
import EditorCore
import XCTest
@testable import Editor

final class HSLSecondaryRendererTests: XCTestCase {
    // Feed the kernels the same display-space numbers as the reference.
    private let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
    private let frame = CGRect(x: -64, y: -80, width: 128, height: 200)

    private func pixel(_ image: CIImage, x: Int = 0) -> SIMD4<Float> {
        var out = SIMD4<Float>.zero
        context.render(image, toBitmap: &out, rowBytes: 16, bounds: CGRect(x: x, y: 0, width: 1, height: 1),
                       format: .RGBAf, colorSpace: nil)
        return out
    }

    func testCorrectionAndAllKeyPreviewsAgreeWithCoreOnTranslucentPixels() {
        var s = HSLSecondary(hue: 355, hueRange: 10, hueSoftness: 40)
        s.temperature = 0.6
        s.tint = -0.4
        s.contrast = 0.25
        s.saturation = 0.75
        s.brightness = 0.03
        s.hueShift = 22
        for rgb in [SIMD3(0.75, 0.2, 0.22), SIMD3(0.75, 0.4, 0.2), SIMD3(0.1, 0.5, 0.3)] {
            let patch = CIImage(color: CIColor(red: rgb.x, green: rgb.y, blue: rgb.z, alpha: 0.5)).cropped(to: frame)
            for inverted in [false, true] {
                s.invert = inverted
                for mode in [nil, SecondaryPreview.colorOnGray, .colorOnBlack, .whiteOnBlack] {
                    s.showMask = mode != nil
                    s.maskPreview = mode ?? .colorOnGray
                    let expected = s.apply(rgb) * 0.5
                    let actual = pixel(HSLSecondaryRenderer.apply(patch, s))
                    for c in 0..<3 { XCTAssertEqual(actual[c], Float(expected[c]), accuracy: 0.003) }
                    XCTAssertEqual(actual.w, 0.5, accuracy: 0.001)
                }
            }
        }
    }

    func testPointAndSpatialKernelsAgreeOnUniformTranslucentKeys() throws {
        // Uniform keys are unchanged by blur. Exercise both paths, including
        // the case where a fractional selection is shown as an overlay.
        let library = try XCTUnwrap(EffectRenderer.library)
        _ = try CIColorKernel(functionName: "secondaryPoint", fromMetalLibraryData: library)
        let patch = CIImage(color: CIColor(red: 0.75, green: 0.4, blue: 0.2, alpha: 0.5)).cropped(to: frame)
        var key = HSLSecondary(hue: 0, hueRange: 10, hueSoftness: 30)
        key.hueShift = 55
        key.temperature = -0.4
        key.brightness = 0.08
        for preview in [nil, SecondaryPreview.colorOnGray, .colorOnBlack, .whiteOnBlack] {
            key.showMask = preview != nil
            key.maskPreview = preview ?? .colorOnGray
            key.blur = 0
            let direct = pixel(HSLSecondaryRenderer.apply(patch, key))
            key.blur = 0.5
            let softened = pixel(HSLSecondaryRenderer.apply(patch, key))
            for i in 0..<4 { XCTAssertEqual(direct[i], softened[i], accuracy: 0.003) }
        }
    }

    func testBlurSoftensOnlyTheKeyInPreviewAndCorrection() {
        let left = CIImage(color: CIColor(red: 1, green: 0, blue: 0))
            .cropped(to: CGRect(x: frame.minX, y: frame.minY, width: 64, height: frame.height))
        let right = CIImage(color: CIColor(red: 0, green: 0, blue: 1)).cropped(to: frame)
        let image = left.composited(over: right)
        var s = HSLSecondary(hue: 0)
        s.blur = 1
        XCTAssertTrue(HSLSecondaryRenderer.apply(image, s) === image)
        s.showMask = true
        s.maskPreview = .whiteOnBlack
        let mask = HSLSecondaryRenderer.apply(image, s)
        XCTAssertEqual(mask.extent, frame)
        let edge = pixel(mask, x: 0).x
        XCTAssertGreaterThan(edge, 0.25)
        XCTAssertLessThan(edge, 0.5)
        XCTAssertEqual(pixel(mask, x: -64).x, 1, accuracy: 0.003)
        XCTAssertEqual(pixel(mask, x: 24).x, 0, accuracy: 0.003)
        s.showMask = false
        s.brightness = 0.2
        let adjusted = pixel(HSLSecondaryRenderer.apply(image, s))
        XCTAssertEqual(adjusted.x, 0.2 * edge, accuracy: 0.003)
        XCTAssertEqual(adjusted.y, adjusted.x, accuracy: 0.003)
        XCTAssertEqual(adjusted.w, 1, accuracy: 0.001)
    }
}
