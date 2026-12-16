import CoreImage
import EditorCore
import ImageIO

/// Moving pictures (animated GIF, APNG, animated WebP and HEIC sequences), read with ImageIO: their frame timing
/// when imported (`MediaItem.animation`), and each frame as it is shown. Transparent parts stay transparent.
enum AnimatedImage {
    /// The frame timing of a picture file with more than one frame and a delay for each; nil for a still picture
    /// (or a file with several pictures that aren't an animation).
    static func animation(of source: CGImageSource) -> StillAnimation? {
        let count = CGImageSourceGetCount(source)
        guard count > 1 else { return nil }
        var durations: [Time] = []
        for i in 0..<count {
            guard let props = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any],
                  let delay = delay(props) else { return nil }
            durations.append(Time(seconds: delay))
        }
        let animation = StillAnimation(frameDurations: durations, loopCount: loopCount(source))
        return animation.isAnimated ? animation : nil
    }

    /// Each format keeps a frame's delay in its own dictionary; the unclamped one is what the file says.
    private static let delayKeys: [(dictionary: CFString, unclamped: CFString, delay: CFString)] = [
        (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFDelayTime),
        (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGDelayTime),
        (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime, kCGImagePropertyWebPDelayTime),
        (kCGImagePropertyHEICSDictionary, kCGImagePropertyHEICSUnclampedDelayTime, kCGImagePropertyHEICSDelayTime),
    ]

    private static func delay(_ props: [CFString: Any]) -> Double? {
        for keys in delayKeys {
            guard let dict = props[keys.dictionary] as? [CFString: Any] else { continue }
            let value = (dict[keys.unclamped] as? Double) ?? (dict[keys.delay] as? Double)
            if let value, value.isFinite, value >= 0 { return value }
        }
        return nil
    }

    private static func loopCount(_ source: CGImageSource) -> Int {
        guard let props = CGImageSourceCopyProperties(source, nil) as? [CFString: Any] else { return 0 }
        let keys: [(CFString, CFString)] = [
            (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFLoopCount),
            (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGLoopCount),
            (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPLoopCount),
            (kCGImagePropertyHEICSDictionary, kCGImagePropertyHEICSLoopCount),
        ]
        for (dictionary, key) in keys {
            if let dict = props[dictionary] as? [CFString: Any], let n = dict[key] as? Int { return max(0, n) }
        }
        return 0
    }
}

/// Decoded frames of moving pictures for the compositor, kept while memory allows (as `StillCache` keeps stills).
final class AnimatedFrameCache {
    static let shared = AnimatedFrameCache()

    private final class Entry {
        let image: CIImage
        let side: Int
        init(image: CIImage, side: Int) { self.image = image; self.side = side }
    }

    private let frames = NSCache<NSString, Entry>()
    // Check a source once per composition, as for stills. An editor in a
    // second window may have opened different bytes at the very same URL.
    private let sources = StillMemory<CGImageSource>(bytes: 16) // one cost unit per open source

    init() {
        frames.totalCostLimit = CacheBudget.device.animatedFrames
    }

    /// One frame, decoded no larger than needed (`maxSide`), with its alpha.
    func image(_ url: URL, frame index: Int, maxSide: CGFloat, ticket: StillTicket = StillTicket()) -> CIImage? {
        let side = max(256, Int(maxSide))
        guard let entry = sources.read(url, side: 1, ticket: ticket, decode: {
            guard let made = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return (made, 1)
        }) else { return nil }
        let key = "\(entry.id)#\(index)" as NSString
        if let hit = frames.object(forKey: key), hit.side >= side { return hit.image }
        let source = entry.bitmap
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, min(max(index, 0), count - 1), options as CFDictionary)
        else { return nil }
        let image = CIImage(cgImage: cg)
        frames.setObject(Entry(image: image, side: side), forKey: key, cost: cg.bytesPerRow * cg.height)
        return image
    }

    func clear() {
        frames.removeAllObjects()
        sources.clear()
    }
}
