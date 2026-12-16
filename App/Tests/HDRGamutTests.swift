import AVFoundation
import CoreImage
import EditorCore
import XCTest
@testable import Editor

final class HDRGamutTests: XCTestCase {
    func testMissingMatrixKeepsKnownHDRTransferInOptimizedExports() throws {
        for signal in [TransferFunction.hlg, .pq] {
            let tags = try XCTUnwrap(MediaOptimizer.colourProperties(of: nil, transfer: signal))
            let expected = HDRRenderer.compositionColor(.hdr(signal))
            XCTAssertEqual(tags[AVVideoTransferFunctionKey] as? String, expected.transfer)
            XCTAssertEqual(tags[AVVideoColorPrimariesKey] as? String, expected.primaries)
            XCTAssertEqual(tags[AVVideoYCbCrMatrixKey] as? String, expected.matrix)
        }
        XCTAssertNil(MediaOptimizer.colourProperties(of: nil, transfer: .sdr))
    }

    func testTaggedPQRotatedPictureKeepsP3AndRec709Highlights() throws {
        // D65 red at 812 nits, independent primary coordinates transformed via XYZ.
        let red = HDRMath.pqEncode(nits: 812)
        let cases: [(CFString, [Double])] = [
            (kCVImageBufferColorPrimaries_P3_D65, [0.753833, 0.045744, -0.001210]),
            (kCVImageBufferColorPrimaries_ITU_R_709_2, [0.627404, 0.069097, 0.016391]),
            (kCVImageBufferColorPrimaries_ITU_R_2020, [1, 0, 0])
        ]
        for (tag, coefficients) in cases {
            let frame = try decode(red: red, transfer: .pq, primaries: tag)
            for i in coefficients.indices {
                XCTAssertEqual(frame[i], coefficients[i] * 4, accuracy: 0.018)
            }
        }
    }

    func testHLGUsesP3LuminanceBeforeDisplayGamma() throws {
        let frame = try decode(red: 1, transfer: .hlg, primaries: kCVImageBufferColorPrimaries_P3_D65)
        let luminance = 0.228975
        let gain = 1000 * pow(luminance, 0.2) / 203
        XCTAssertEqual(frame[0], 0.753833 * gain, accuracy: 0.01)
        XCTAssertEqual(frame[1], 0.045744 * gain, accuracy: 0.004)
        XCTAssertEqual(frame[2], -0.001210 * gain, accuracy: 0.001)
    }

    private func decode(red: Double, transfer: TransferFunction, primaries: CFString) throws -> [Double] {
        var made: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        XCTAssertEqual(CVPixelBufferCreate(nil, 32, 16, HDRRenderer.renderFormat, attributes as CFDictionary, &made),
                       kCVReturnSuccess)
        let buffer = try XCTUnwrap(made)
        let color = try XCTUnwrap(CIColor(red: red, green: 0, blue: 0, alpha: 1, colorSpace: HDRRenderer.linear2020))
        let area = CGRect(x: 0, y: 0, width: 32, height: 16)
        let context = Compositor.hdrFinalContext
        context.render(CIImage(color: color).cropped(to: area), to: buffer, bounds: area, colorSpace: nil)
        HDRRenderer.tag(buffer, transfer)
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, primaries, .shouldPropagate)
        let picture = HDRRenderer.sourceImage(buffer, transfer: HDRRenderer.transfer(of: buffer)).oriented(.right)
        XCTAssertEqual(picture.extent.size, CGSize(width: 16, height: 32))
        var result = [Float](repeating: 0, count: 4)
        context.render(picture, toBitmap: &result, rowBytes: 16, bounds: CGRect(x: 8, y: 16, width: 1, height: 1),
                       format: .RGBAf, colorSpace: nil)
        return result.map { Double($0) }
    }
}
