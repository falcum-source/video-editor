import CoreImage
import EditorCore
import XCTest
@testable import Editor

/// A uniform patch moving horizontally by two pixels per sample. Its
/// overlapping centre must keep both its radiance and original coverage.
final class ShutterExposureTests: XCTestCase {
    private let context = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false,
                                               .workingFormat: NSNumber(value: CIFormat.RGBAh.rawValue)])

    func testMovingSolidAndTranslucentHDRKeepTheirBrightness() {
        checkExposure(samples: 16, pixel: [1, 0.75, 0.5, 1])
        checkExposure(samples: 16, pixel: [2, 0.25, 0.125, 0.5])
        checkExposure(samples: 5, pixel: [2, 0.25, 0.125, 0.5])
    }

    private func checkExposure(samples: Int, pixel: [Float]) {
        let size = CGSize(width: 64, height: 32)
        let bitmap = Array(repeating: pixel, count: 64 * 32).flatMap { $0 }
        let image = CIImage(bitmapData: bitmap.withUnsafeBytes { Data($0) }, bytesPerRow: 64 * 16,
                            size: size, format: .RGBAf, colorSpace: nil)
        let frame = FrameRate.fps30.frame
        var clip = Clip(mediaID: UUID(), start: .zero, duration: Time(seconds: 1))
        let distance = Double(samples) / 64
        clip.keyframes.x = [Keyframe(time: .zero, value: -distance), Keyframe(time: frame, value: distance)]
        let placed = MotionBlur.place(image, in: size, clip: clip, at: frame.scaled(by: 0.5), frame: frame,
                                      shutter: 360)
        let left = 1 - samples
        let right = 63 - left
        XCTAssertEqual(placed.extent.minX, CGFloat(left), accuracy: 0.001)
        XCTAssertEqual(placed.extent.maxX, CGFloat(right + 1), accuracy: 0.001)
        let columns = right - left + 1
        var row = [Float](repeating: 0, count: columns * 4)
        context.render(placed, toBitmap: &row, rowBytes: columns * 16,
                       bounds: CGRect(x: left, y: 16, width: columns, height: 1), format: .RGBAf, colorSpace: nil)
        for x in left...right {
            let copies = min(samples, (x - left) / 2 + 1, (right - x) / 2 + 1)
            for channel in pixel.indices {
                let expected = pixel[channel] * Float(copies) / Float(samples)
                XCTAssertEqual(row[(x - left) * 4 + channel], expected, accuracy: 0.004, "x=\(x), channel=\(channel), taps=\(samples)")
            }
        }
    }

    func testDissolveFallbackIncludesBothNonoverlappingEdges() throws {
        let white = CIImage(color: .white)
        let a = white.cropped(to: CGRect(x: -3, y: 0, width: 2, height: 1))
        let b = white.cropped(to: CGRect(x: 1, y: 0, width: 2, height: 1))
        let extent = a.extent.union(b.extent)
        let result = ColorGradeRenderer.dissolve(a, b, 0.25, extent: extent)
        XCTAssertEqual(result.extent, extent)
        var row = [Float](repeating: 0, count: 24)
        context.render(result, toBitmap: &row, rowBytes: 96, bounds: extent, format: .RGBAf, colorSpace: nil)
        for (x, coverage) in [Float](arrayLiteral: 0.75, 0.75, 0, 0, 0.25, 0.25).enumerated() {
            XCTAssertEqual(row[x * 4], coverage, accuracy: 0.005)
            XCTAssertEqual(row[x * 4 + 3], coverage, accuracy: 0.005)
        }
    }

    func testKernelAndRotatedFirstAndLastFramesKeepOpaqueCentre() throws {
        let data = try XCTUnwrap(EffectRenderer.library)
        _ = try CIColorKernel(functionName: "gradeMix", fromMetalLibraryData: data)
        let size = CGSize(width: 96, height: 64)
        let image = CIImage(color: .white).cropped(to: CGRect(origin: .zero, size: size))
        let frame = FrameRate.fps30.frame
        var clip = Clip(mediaID: UUID(), start: .zero, duration: frame.scaled(by: 3))
        let last = clip.duration - frame
        clip.keyframes.rotation = [Keyframe(time: .zero, value: -50), Keyframe(time: last, value: 50)]
        for time in [Time.zero, last] {
            let placed = MotionBlur.place(image, in: size, clip: clip, at: time, frame: frame, shutter: 360)
            XCTAssertGreaterThan(placed.extent.height, size.height)
            var pixel = [Float](repeating: 0, count: 4)
            context.render(placed, toBitmap: &pixel, rowBytes: 16, bounds: CGRect(x: 48, y: 32, width: 1, height: 1),
                           format: .RGBAf, colorSpace: nil)
            for value in pixel { XCTAssertEqual(value, 1, accuracy: 0.005) }
        }
    }
}
