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
}
