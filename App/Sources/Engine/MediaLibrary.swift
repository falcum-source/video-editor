import AVFoundation
import EditorCore
import ImageIO
import UniformTypeIdentifiers

/// The opened media files of a project: each file's tracks are loaded once, so rebuilding the timeline after an
/// edit needs no waiting.
final class MediaLibrary {
    struct Loaded {
        let asset: AVURLAsset
        let video: AVAssetTrack?
        let audio: AVAssetTrack?
        let naturalSize: CGSize
        let preferredTransform: CGAffineTransform
        /// How long the file plays.
        let length: Time
    }

    let folder: URL
    /// Reversed copies of files, for reversed clips (ReverseProxy.swift).
    let reversed = ReversedMedia()
    private var loaded: [UUID: Loaded] = [:]
    private let lock = NSLock()

    init(folder: URL) { self.folder = folder }

    func url(_ item: MediaItem) -> URL { folder.appendingPathComponent(item.fileName) }

    func entry(_ id: UUID) -> Loaded? {
        lock.lock(); defer { lock.unlock() }
        return loaded[id]
    }

    /// Opens every video and audio file of the project that isn't open yet, or whose file changed (an optimised
    /// copy took its place, or that was undone).
    func open(_ items: [MediaItem]) async {
        for item in items where (item.kind == .video || item.kind == .audio)
            && entry(item.id)?.asset.url.standardizedFileURL != url(item).standardizedFileURL {
            let asset = AVURLAsset(url: url(item), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let video = try? await asset.loadTracks(withMediaType: .video).first
            let audio = try? await asset.loadTracks(withMediaType: .audio).first
            let entry = await MediaLibrary.load(asset, video: video, audio: audio, length: item.duration)
            lock.withLock { loaded[item.id] = entry }
        }
    }

    /// Reads what the timeline builder needs from an opened file.
    static func load(_ asset: AVURLAsset, video: AVAssetTrack?, audio: AVAssetTrack?, length: Time) async -> Loaded {
        var size = CGSize.zero, transform = CGAffineTransform.identity
        if let video, let (s, t) = try? await video.load(.naturalSize, .preferredTransform) { size = s; transform = t }
        return Loaded(asset: asset, video: video, audio: audio, naturalSize: size, preferredTransform: transform, length: length)
    }

    /// Opens a file that isn't part of a project (the black filler video).
    static func open(_ url: URL) async -> Loaded? {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let duration = try? await asset.load(.duration), duration.isNumeric, duration > .zero else { return nil }
        let video = try? await asset.loadTracks(withMediaType: .video).first
        let audio = try? await asset.loadTracks(withMediaType: .audio).first
        guard video != nil || audio != nil else { return nil }
        return await load(asset, video: video, audio: audio, length: Time(duration))
    }

    enum ImportFailure: LocalizedError {
        /// A picture the system can't read.
        case unreadablePicture
        /// A file with no picture or sound in it, or one that plays for no time.
        case noPictureOrSound

        var errorDescription: String? {
            switch self {
            case .unreadablePicture: return "the picture can't be read"
            case .noPictureOrSound: return "no video or sound was found in it"
            }
        }
    }

    /// Copies a file into the project and reads what it is. The original is left alone, unless `moving`: a
    /// temporary file of the app's own is moved in instead, which is quicker for a large video.
    func importFile(at source: URL, name: String? = nil, moving: Bool = false) async throws -> MediaItem {
        let id = UUID()
        let ext = source.pathExtension.isEmpty ? "mov" : source.pathExtension.lowercased()
        let fileName = id.uuidString + "." + ext
        let target = folder.appendingPathComponent(fileName)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if moving {
            try FileManager.default.moveItem(at: source, to: target)
        } else {
            try FileManager.default.copyItem(at: source, to: target)
        }
        do {
            return try await describe(target, id: id, name: name ?? source.deletingPathExtension().lastPathComponent)
        } catch {
            try? FileManager.default.removeItem(at: target)
            throw error
        }
    }

    private func describe(_ url: URL, id: UUID, name: String) async throws -> MediaItem {
        let type = UTType(filenameExtension: url.pathExtension)
        if type?.conforms(to: .image) == true {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  var w = props[kCGImagePropertyPixelWidth] as? Int, var h = props[kCGImagePropertyPixelHeight] as? Int
            else { throw ImportFailure.unreadablePicture }
            // Orientations 5–8 are turned a quarter: the picture is shown upright, so its sides swap.
            if let o = props[kCGImagePropertyOrientation] as? Int, o >= 5 { swap(&w, &h) }
            var item = MediaItem(id: id, name: name, kind: .image, fileName: url.lastPathComponent, duration: .zero,
                                 width: w, height: h)
            // An animated GIF, APNG or WebP plays its frames by the clip's clock (AnimatedImages.swift).
            item.animation = AnimatedImage.animation(of: source)
            return item
        }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        var duration = try await asset.load(.duration)
        let video = try await asset.loadTracks(withMediaType: .video).first
        let audio = try await asset.loadTracks(withMediaType: .audio).first
        // A file is as long as its longest track. Where the sound runs on a little after the last picture, a clip
        // reaching the file's end would end on frames with nothing in them, so such a video is as long as its
        // picture. A longer stretch of sound alone (a second or more) is kept.
        if let video, let picture = try? await video.load(.timeRange), picture.end.isNumeric, picture.end > .zero {
            let over = duration - picture.end
            if over > CMTime(value: 1, timescale: 1000), over < CMTime(value: 1, timescale: 1) { duration = picture.end }
        }
        guard duration.isNumeric, duration > .zero, video != nil || audio != nil else { throw ImportFailure.noPictureOrSound }
        var item = MediaItem(id: id, name: name, kind: video != nil ? .video : .audio, fileName: url.lastPathComponent,
                             duration: Time(duration), hasAudio: audio != nil)
        if let video {
            let (size, transform, rate) = try await video.load(.naturalSize, .preferredTransform, .nominalFrameRate)
            let upright = size.applying(transform)
            item.width = Int(abs(upright.width).rounded()); item.height = Int(abs(upright.height).rounded())
            if rate > 0 { item.frameRate = MediaLibrary.frameRate(rate) }
            // HDR or not (HLG, PQ, Dolby Vision), for the project's colour suggestion and tone mapping (HDR.swift).
            item.color = await MediaLibrary.colorInfo(of: video)
        }
        return item
    }

    /// What a video track's picture is, from its format description: transfer function, primaries, bit depth,
    /// and Dolby Vision (a 'dvh1' / 'dvhe' track, or one with a Dolby Vision configuration box, as iPhones write).
    static func colorInfo(of track: AVAssetTrack) async -> MediaColorInfo? {
        guard let formats = try? await track.load(.formatDescriptions), let format = formats.first else { return nil }
        let ext = (CMFormatDescriptionGetExtensions(format) as? [String: Any]) ?? [:]
        let transfer = ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String
        let primaries = ext[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String
        let depth = (ext[kCMFormatDescriptionExtension_BitsPerComponent as String] as? NSNumber)?.intValue
        let atoms = (ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any]) ?? [:]
        let codec = CMFormatDescriptionGetMediaSubType(format)
        // 'dvh1' and 'dvhe': Dolby Vision HEVC.
        let dolbyCodecs: Set<FourCharCode> = [0x6476_6831, 0x6476_6865]
        let dolby = dolbyCodecs.contains(codec) || ["dvcC", "dvvC", "dvwC"].contains { atoms[$0] != nil }
        return MediaColorInfo.detect(transferFunction: transfer, primaries: primaries, dolbyVision: dolby, bitDepth: depth)
    }

    static func frameRate(_ fps: Float) -> FrameRate {
        let known: [FrameRate] = [.ntsc24, .fps24, .fps25, .ntsc30, .fps30, .fps50, .ntsc60, .fps60, FrameRate(120), FrameRate(240)]
        if let match = known.first(where: { abs($0.framesPerSecond - Double(fps)) < 0.005 }) { return match }
        return FrameRate(Int64((Double(fps) * 1000).rounded()), 1000)
    }
}
