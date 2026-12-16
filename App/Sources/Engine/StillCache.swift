import CoreImage
import EditorCore
import ImageIO

enum StillImage {
    /// HEIF can hold several pictures. Its primary photo need not be image zero.
    /// Animated sequences instead start on their first timed frame.
    static func index(_ source: CGImageSource, animated: Bool = false) -> Int {
        let count = CGImageSourceGetCount(source)
        guard !animated, count > 1 else { return 0 }
        guard let index = Int(exactly: CGImageSourceGetPrimaryImageIndex(source)) else { return 0 }
        return (0..<count).contains(index) ? index : 0
    }

    static func decode(_ url: URL, side: Int, animated: Bool = false) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL,
                                                      [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, index(source, animated: animated), options as CFDictionary)
    }
}

final class StillCache: Sendable {
    static let shared = StillCache()
    private let images = StillMemory<CIImage>(bytes: CacheBudget.device.stills)

    func frame(_ url: URL, side: Int, ticket: StillTicket) -> StillMemory<CIImage>.Entry? {
        images.read(url, side: side, ticket: ticket) {
            guard let cg = StillImage.decode(url, side: side) else { return nil }
            return (CIImage(cgImage: cg), cg.bytesPerRow * cg.height)
        }
    }

    func image(_ url: URL, maxSide: CGFloat) -> CIImage? {
        frame(url, side: max(256, Int(maxSide)), ticket: StillTicket())?.bitmap
    }

    func clear() { images.clear() }
}
