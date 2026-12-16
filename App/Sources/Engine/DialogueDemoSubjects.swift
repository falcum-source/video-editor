#if DEBUG
import CoreVideo
import UIKit

/// Two original silhouettes with distinct, textured helmets for repeatable
/// manual picks. The movie contains no faces, audio, or external artwork.
enum DialogueDemoSubjects {
    @MainActor
    static func make(at url: URL, landscape: Data) async throws {
        guard let ridge = UIImage(data: landscape)?.cgImage,
              let left = scout(amber: true), let right = scout(amber: false) else {
            throw SampleMedia.Failure.cannotWrite
        }
        // Reuse the three stills. At 30 fps the 60 fps project's frame 44
        // lands exactly on sample 22. No frames are accumulated in memory.
        try await SampleMedia.writeVideo(at: url, width: 640, height: 360, seconds: 9, fps: 30) { buffer, index, _ in
            guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return false }
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            guard let base = CVPixelBufferGetBaseAddress(buffer),
                  let c = CGContext(data: base, width: 640, height: 360, bitsPerComponent: 8,
                                    bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                    space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue |
                                        CGImageAlphaInfo.premultipliedFirst.rawValue) else { return false }
            c.scaleBy(x: 0.5, y: 0.5)
            c.draw(ridge, in: CGRect(x: 0, y: 0, width: 1280, height: 720))
            c.draw(left, in: placement(sample: index, amber: true))
            c.draw(right, in: placement(sample: index, amber: false))
            return true
        }
    }

    // Quartz coordinates. At the opening pick the visors are exactly at
    // (0.25, 0.50) and (0.75, 0.50) in the displayed picture.
    static func placement(sample: Int, amber: Bool) -> CGRect {
        let t = CGFloat(sample - 22) / 30
        let x = amber ? 320 + 70 * sin(1.7 * t) : 960 - 65 * sin(1.4 * t)
        let y = 360 + 15 * sin((amber ? 2.4 : -2.1) * t)
        return CGRect(x: x - 96, y: y - 204, width: 192, height: 276)
    }

    @MainActor
    private static func scout(amber: Bool) -> CGImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 192, height: 276), format: format).image { renderer in
            let c = renderer.cgContext
            func facet(_ rgb: Int, _ points: [(CGFloat, CGFloat)]) {
                c.setFillColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                               blue: CGFloat(rgb & 255) / 255, alpha: 1)
                c.addLines(between: points.map { CGPoint(x: $0.0, y: $0.1) })
                c.fillPath()
            }
            let light = amber ? 0xffb03d : 0x42edff
            let trim = amber ? 0xd33e32 : 0x3869c8
            let shell = amber ? 0xffdfb3 : 0xb1d9ff
            if !amber {
                c.translateBy(x: 192, y: 0)
                c.scaleBy(x: -1, y: 1)
            }
            // Boots, jacket and shoulder plates.
            facet(0x091425, [(33,276),(48,182),(30,136),(62,110),(134,108),(158,160),
                             (144,186),(173,276),(120,276),(98,219),(82,276)])
            facet(0x243958, [(47,144),(130,117),(142,180),(108,207),(49,190)])
            facet(trim, [(15,125),(54,106),(99,141),(137,112),(179,153),(141,174),(99,161),(46,178),(6,154)])
            facet(shell, [(11,127),(53,110),(73,129),(10,146)])
            facet(light, [(83,144),(128,133),(101,176)])
            facet(0x0c1a35, [(20,152),(49,168),(31,224),(2,210)])
            facet(trim, [(5,195),(38,205),(32,218),(2,207)])
            // Different helmet contours and asymmetric visor marks give the
            // tracker features beyond a flat block of colour.
            facet(0x081126, [(26,42),(65,9),(132,9),(166,55),(145,113),(99,137),(35,102)])
            if amber {
                facet(shell, [(29,57),(51,11),(128,11),(160,49),(99,42)])
                facet(trim, [(64,10),(89,10),(111,45),(90,44)])
            } else {
                facet(shell, [(18,5),(68,28),(124,6),(157,46),(78,49),(29,78)])
                facet(trim, [(30,20),(78,38),(42,52)])
            }
            facet(light, [(46,60),(97,53),(155,61),(141,86),(94,93),(54,83)])
            facet(0x0d2341, [(59,65),(132,61),(112,76),(66,78)])
            facet(0xffffff, [(87,65),(103,63),(92,74),(77,75)])
            facet(trim, [(46,89),(103,105),(143,91),(121,115),(85,118)])
            facet(shell, [(23,63),(44,58),(48,86),(26,92)])
        }.cgImage
    }
}
#endif
