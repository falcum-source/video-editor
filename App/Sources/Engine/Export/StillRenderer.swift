import AVFoundation
import CoreImage
import EditorCore
import ImageIO
import UIKit

/// Why a still or animated picture couldn't be made, in words for the user.
enum StillExportError: LocalizedError {
    case formatNotSupported(String)
    case nothingInRange
    case writingFailed

    var errorDescription: String? {
        switch self {
        case .formatNotSupported(let name):
            return "This iPhone or iPad can't write \(name) pictures. Choose another format."
        case .nothingInRange:
            return "The part of the timeline to export is empty."
        case .writingFailed:
            return "Writing the picture failed."
        }
    }
}

/// Draws frames of the timeline as pictures, with every effect, through the same video composition as export, and
/// writes them with ImageIO.
enum StillRenderer {
    /// An image generator that draws the timeline at exactly this size and at exactly the asked time (no tolerance:
    /// the frame at the playhead, not the nearest key frame).
    static func generator(_ built: BuiltTimeline, width: Int, height: Int, frameRate: FrameRate) -> AVAssetImageGenerator {
        let copy = built.videoComposition.mutableCopy() as? AVMutableVideoComposition ?? built.videoComposition
        copy.renderSize = CGSize(width: width, height: height)
        copy.frameDuration = frameRate.frameCM
        copy.renderScale = 1
        let generator = AVAssetImageGenerator(asset: built.composition)
        generator.videoComposition = copy
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        // The composition's render size is the picture's size; nothing is scaled after it.
        generator.maximumSize = .zero
        return generator
    }

    /// The type identifiers ImageIO can write on this device (asked once).
    static let writableTypes: Set<String> = {
        Set((CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? [])
    }()

    static func canWrite(_ format: StillImageFormat) -> Bool { writableTypes.contains(format.typeIdentifier) }

    /// GIF and APNG are always there; animated WebP only where ImageIO can write WebP (it reads it from iOS 14,
    /// but writing isn't promised).
    static func canWrite(_ format: AnimatedImageFormat) -> Bool { writableTypes.contains(format.typeIdentifier) }

    static func write(_ image: CGImage, format: StillImageFormat, quality: Double, to url: URL) throws {
        guard canWrite(format) else { throw StillExportError.formatNotSupported(format.title) }
        try? FileManager.default.removeItem(at: url)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, format.typeIdentifier as CFString, 1, nil)
        else { throw StillExportError.writingFailed }
        var properties: [CFString: Any] = [:]
        if format.isLossy { properties[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw StillExportError.writingFailed }
    }

    /// The pictures side by side, `columns` across, with a thin dark gap, at the first picture's size each.
    static func contactSheet(_ images: [CGImage], columns: Int) -> CGImage? {
        guard let first = images.first else { return nil }
        let columns = max(1, min(columns, images.count))
        let rows = (images.count + columns - 1) / columns
        let gap = max(2, first.width / 80)
        let width = columns * first.width + (columns + 1) * gap
        let height = rows * first.height + (rows + 1) * gap
        // Sheets can get very large: kept within 16 384 pixels a side.
        guard width <= 16_384, height <= 16_384 else {
            let scale = min(16_384 / Double(width), 16_384 / Double(height))
            let smaller = images.compactMap { scaled($0, by: scale) }
            return smaller.count == images.count ? contactSheet(smaller, columns: columns) : nil
        }
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(gray: 0.08, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        for (i, image) in images.enumerated() {
            let column = i % columns, row = i / columns
            // Core Graphics counts from the bottom: the first row goes at the top.
            let x = gap + column * (first.width + gap)
            let y = height - (row + 1) * (first.height + gap)
            context.draw(image, in: CGRect(x: x, y: y, width: first.width, height: first.height))
        }
        return context.makeImage()
    }

    private static func scaled(_ image: CGImage, by scale: Double) -> CGImage? {
        let w = max(1, Int(Double(image.width) * scale)), h = max(1, Int(Double(image.height) * scale))
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return context.makeImage()
    }
}

/// Renders a range of the timeline to an animated GIF, APNG or WebP. Frames are drawn one at a time and handed to
/// ImageIO with their delays; fewer colours (posterised, optionally dithered first) make smaller files.
enum AnimatedRenderer {
    static func run(_ built: BuiltTimeline, project: Project, settings: AnimatedExportSettings, to url: URL,
                    progress: @escaping @Sendable (Double) -> Void) async throws {
        let format = settings.format
        guard StillRenderer.canWrite(format) else { throw StillExportError.formatNotSupported(format.title) }
        let frames = settings.frames(in: project)
        guard !frames.isEmpty else { throw StillExportError.nothingInRange }
        let size = settings.size(for: project.settings)
        let generator = StillRenderer.generator(built, width: size.width, height: size.height,
                                                frameRate: project.settings.frameRate)
        try? FileManager.default.removeItem(at: url)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, format.typeIdentifier as CFString,
                                                                frames.count, nil)
        else { throw StillExportError.writingFailed }
        CGImageDestinationSetProperties(destination, fileProperties(format, loopCount: settings.loopCount) as CFDictionary)
        let reducer = ColorReducer(settings)
        do {
            for (i, frame) in frames.enumerated() {
                try Task.checkCancellation()
                let drawn = try await generator.image(at: frame.time.cm).image
                let image = reducer.reduce(drawn) ?? drawn
                CGImageDestinationAddImage(destination, image, frameProperties(format, delay: frame.delay) as CFDictionary)
                progress(Double(i + 1) / Double(frames.count) * 0.97)
            }
            try Task.checkCancellation()
            guard CGImageDestinationFinalize(destination) else { throw StillExportError.writingFailed }
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        progress(1)
    }

    static func fileProperties(_ format: AnimatedImageFormat, loopCount: Int) -> [CFString: Any] {
        let loops = max(0, loopCount)
        switch format {
        case .gif: return [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: loops]]
        case .apng: return [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGLoopCount: loops]]
        case .webP: return [kCGImagePropertyWebPDictionary: [kCGImagePropertyWebPLoopCount: loops]]
        }
    }

    static func frameProperties(_ format: AnimatedImageFormat, delay: Double) -> [CFString: Any] {
        switch format {
        case .gif:
            // Players treat a clamped delay under 0.02 s as 0.1 s: both are written.
            return [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay,
                                                    kCGImagePropertyGIFUnclampedDelayTime: delay]]
        case .apng:
            return [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGDelayTime: delay,
                                                    kCGImagePropertyAPNGUnclampedDelayTime: delay]]
        case .webP:
            return [kCGImagePropertyWebPDictionary: [kCGImagePropertyWebPDelayTime: delay,
                                                     kCGImagePropertyWebPUnclampedDelayTime: delay]]
        }
    }
}

/// Fewer colours for an animated picture: dithering (noise that hides banding) then posterising to a few levels
/// per channel. GIF is always cut to a 256-colour palette by ImageIO afterwards.
private struct ColorReducer {
    let levels: Int?
    let dither: Double
    let context = CIContext(options: [.cacheIntermediates: false])

    init(_ settings: AnimatedExportSettings) {
        levels = settings.colorQuality.levelsPerChannel
        if !settings.dithering {
            dither = 0
        } else if let levels {
            // About half a step between two levels.
            dither = 0.5 / Double(max(1, levels - 1))
        } else {
            // Full colour: only the GIF palette needs it.
            dither = settings.format == .gif ? 0.03 : 0
        }
    }

    func reduce(_ image: CGImage) -> CGImage? {
        guard levels != nil || dither > 0 else { return nil }
        var picture = CIImage(cgImage: image)
        if dither > 0, let filter = CIFilter(name: "CIDither") {
            filter.setValue(picture, forKey: kCIInputImageKey)
            filter.setValue(dither, forKey: kCIInputIntensityKey)
            picture = filter.outputImage ?? picture
        }
        if let levels, let filter = CIFilter(name: "CIColorPosterize") {
            filter.setValue(picture, forKey: kCIInputImageKey)
            filter.setValue(levels, forKey: "inputLevels")
            picture = filter.outputImage ?? picture
        }
        return context.createCGImage(picture, from: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
}
