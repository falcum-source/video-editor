import Foundation

// Settings for exporting pictures instead of a video: a still frame, frames every few seconds, and animated
// images (GIF, APNG, animated WebP). Plain values; the engine draws the frames with the same compositor as export.

/// The file type of a still.
public enum StillImageFormat: String, Codable, CaseIterable, Sendable, Identifiable {
    case png, jpeg, heic

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .png: return "PNG"
        case .jpeg: return "JPEG"
        case .heic: return "HEIC"
        }
    }
    public var fileExtension: String { self == .jpeg ? "jpg" : rawValue }
    /// Uniform type identifier, for ImageIO.
    public var typeIdentifier: String {
        switch self {
        case .png: return "public.png"
        case .jpeg: return "public.jpeg"
        case .heic: return "public.heic"
        }
    }
    /// JPEG and HEIC take a quality; PNG is lossless.
    public var isLossy: Bool { self != .png }
}

/// One frame as a picture.
public struct StillExportSettings: Hashable, Codable, Sendable {
    public var format: StillImageFormat
    /// `.project` for the project's full size, or any other size (the same rules as video export, but odd sizes
    /// are fine: the picture isn't encoded as video, see `size(for:)`).
    public var resolution: ExportResolution
    /// 0…1, for JPEG and HEIC.
    public var quality: Double

    public init(format: StillImageFormat = .png, resolution: ExportResolution = .project, quality: Double = 0.9) {
        self.format = format; self.resolution = resolution; self.quality = quality
    }

    /// The picture's size for a project: the export size rules (sizes kept even, 16…8192).
    public func size(for project: ProjectSettings) -> (width: Int, height: Int) {
        resolution.size(projectWidth: project.width, projectHeight: project.height)
    }

    public var clampedQuality: Double { quality.isFinite ? min(max(quality, 0), 1) : 0.9 }
}

/// Pictures every so often over a part of the timeline: thumbnails, or a contact sheet.
public struct FrameSequenceSettings: Hashable, Codable, Sendable {
    public var still: StillExportSettings
    /// Seconds between pictures (at least one frame).
    public var interval: Double
    public var range: ExportRange
    /// Also put the pictures together on one sheet, this many across (nil: no sheet).
    public var contactSheetColumns: Int?

    public init(still: StillExportSettings = StillExportSettings(format: .jpeg, resolution: .custom(width: 640, height: 0)),
                interval: Double = 10, range: ExportRange = .whole, contactSheetColumns: Int? = nil) {
        self.still = still; self.interval = interval; self.range = range; self.contactSheetColumns = contactSheetColumns
    }

    /// The most pictures one run makes.
    public static let maxFrames = 1000

    /// When each picture is taken, on the project's frames: the range's start, then every `interval`, never at
    /// or past the range's end. At most `maxFrames`.
    public func times(in project: Project) -> [Time] {
        guard let window = range.resolve(in: project) else { return [] }
        let rate = project.settings.frameRate
        let step = max(rate.frame, Time(seconds: interval.isFinite && interval > 0 ? interval : 10))
        var out: [Time] = []
        var k: Int64 = 0
        while out.count < FrameSequenceSettings.maxFrames {
            // From the start each time (not added up), so the steps don't drift.
            let t = rate.floor(window.start + Time(flicks: step.flicks * k))
            guard t < window.end else { break }
            if out.last != t { out.append(t) }
            k += 1
        }
        return out
    }
}

/// An animated picture format.
public enum AnimatedImageFormat: String, Codable, CaseIterable, Sendable, Identifiable {
    case gif, apng, webP

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .gif: return "GIF"
        case .apng: return "Animated PNG"
        case .webP: return "Animated WebP"
        }
    }
    public var fileExtension: String {
        switch self {
        case .gif: return "gif"
        case .apng: return "png"
        case .webP: return "webp"
        }
    }
    public var typeIdentifier: String {
        switch self {
        case .gif: return "com.compuserve.gif"
        case .apng: return "public.png"
        case .webP: return "org.webmproject.webp"
        }
    }
    /// GIF stores frame delays in hundredths of a second; the others in finer steps.
    public var delayStep: Double { self == .gif ? 0.01 : 0.001 }
}

/// How many colours the picture keeps. GIF has at most 256 per frame whatever is chosen; fewer make smaller files.
public enum AnimatedColorQuality: String, Codable, CaseIterable, Sendable, Identifiable {
    case low, medium, high

    public var id: String { rawValue }
    public var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
    /// Levels per colour channel the frames are reduced to before encoding (nil: left to the encoder).
    public var levelsPerChannel: Int? {
        switch self {
        case .low: return 4      // 64 colours
        case .medium: return 6   // 216 colours, fits a GIF palette exactly
        case .high: return nil
        }
    }
}

public struct AnimatedExportSettings: Hashable, Codable, Sendable {
    public var format: AnimatedImageFormat
    /// The picture's width in pixels (the height follows the project's shape).
    public var width: Int
    /// Frames per second, 1…50 (GIF can't time frames closer than 1/50 s in most players).
    public var fps: Double
    /// How many times it plays; 0: for ever.
    public var loopCount: Int
    public var colorQuality: AnimatedColorQuality
    /// Spread the colour error over neighbouring pixels (dithering): smoother gradients, larger files.
    public var dithering: Bool
    public var range: ExportRange

    public static let widthRange = 16...2048
    public static let fpsRange: ClosedRange<Double> = 1...50
    /// The most frames one export makes (memory and file size).
    public static let maxFrames = 1500

    public init(format: AnimatedImageFormat = .gif, width: Int = 480, fps: Double = 15, loopCount: Int = 0,
                colorQuality: AnimatedColorQuality = .medium, dithering: Bool = true, range: ExportRange = .whole) {
        self.format = format; self.width = width; self.fps = fps; self.loopCount = loopCount
        self.colorQuality = colorQuality; self.dithering = dithering; self.range = range
    }

    public var clampedFPS: Double {
        fps.isFinite ? min(max(fps, Self.fpsRange.lowerBound), Self.fpsRange.upperBound) : 15
    }

    /// The picture's size: `width` (within 16…2048), the height from the project's shape; at least 1 pixel.
    public func size(for project: ProjectSettings) -> (width: Int, height: Int) {
        let w = min(max(width, Self.widthRange.lowerBound), Self.widthRange.upperBound)
        let h = Int((Double(w) * Double(max(1, project.height)) / Double(max(1, project.width))).rounded())
        return (w, max(1, h))
    }

    /// When each frame is taken (timeline time) and how long each shows, in seconds. Delays are rounded to the
    /// format's step with the rounding error carried on, so the whole plays as long as the range.
    public func frames(in project: Project) -> [(time: Time, delay: Double)] {
        guard let window = range.resolve(in: project) else { return [] }
        let fps = clampedFPS
        let count = min(Self.maxFrames, max(1, Int((window.duration.seconds * fps).rounded(.up))))
        let step = format.delayStep
        var out: [(time: Time, delay: Double)] = []
        var shown = 0.0
        for i in 0..<count {
            let time = window.start + Time(seconds: Double(i) / fps)
            guard time < window.end else { break }
            let end = min(window.duration.seconds, Double(i + 1) / fps)
            // The delay that brings the total to this frame's end, on the format's steps.
            let delay = max(step, ((end - shown) / step).rounded() * step)
            shown += delay
            out.append((time, delay))
        }
        return out
    }

    /// About how many bytes the file takes. Rough: animated pictures compress very differently with the content.
    public func estimatedFileSize(project: Project) -> Int64 {
        let size = size(for: project.settings)
        let frames = Double(frames(in: project).count)
        var bytesPerPixel: Double
        switch format {
        case .gif: bytesPerPixel = 0.45
        case .apng: bytesPerPixel = 1.2
        case .webP: bytesPerPixel = 0.25
        }
        switch colorQuality {
        case .low: bytesPerPixel *= 0.6
        case .medium: bytesPerPixel *= 0.8
        case .high: break
        }
        if dithering { bytesPerPixel *= 1.25 }
        return Int64((Double(size.width * size.height) * frames * bytesPerPixel).rounded())
    }
}
