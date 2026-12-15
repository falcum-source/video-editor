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
    private let sources = NSCache<NSURL, CGImageSource>()

    init() {
        frames.totalCostLimit = Int(min(ProcessInfo.processInfo.physicalMemory / 10, 512 << 20))
        sources.countLimit = 16
    }

    /// One frame, decoded no larger than needed (`maxSide`), with its alpha.
    func image(_ url: URL, frame index: Int, maxSide: CGFloat) -> CIImage? {
        let side = max(256, Int(maxSide))
        let key = "\(url.path)#\(index)" as NSString
        if let entry = frames.object(forKey: key), entry.side >= side { return entry.image }
        let source: CGImageSource
        if let open = sources.object(forKey: url as NSURL) {
            source = open
        } else {
            guard let made = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            sources.setObject(made, forKey: url as NSURL)
            source = made
        }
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
        sources.removeAllObjects()
    }
}
