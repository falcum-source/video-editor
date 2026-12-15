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
    }

    let folder: URL
    private var loaded: [UUID: Loaded] = [:]
    private let lock = NSLock()

    init(folder: URL) { self.folder = folder }

    func url(_ item: MediaItem) -> URL { folder.appendingPathComponent(item.fileName) }

    func entry(_ id: UUID) -> Loaded? {
        lock.lock(); defer { lock.unlock() }
        return loaded[id]
    }

    /// Opens every video and audio file of the project that isn't open yet.
    func open(_ items: [MediaItem]) async {
        for item in items where item.kind != .image && entry(item.id) == nil {
            let asset = AVURLAsset(url: url(item), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let video = try? await asset.loadTracks(withMediaType: .video).first
            let audio = try? await asset.loadTracks(withMediaType: .audio).first
            var size = CGSize.zero, transform = CGAffineTransform.identity
            if let video, let (s, t) = try? await video.load(.naturalSize, .preferredTransform) { size = s; transform = t }
            lock.lock()
            loaded[item.id] = Loaded(asset: asset, video: video, audio: audio, naturalSize: size, preferredTransform: transform)
            lock.unlock()
        }
    }

    enum ImportFailure: Error { case unreadable }

    /// Copies a file into the project and reads what it is. The original is left alone.
    func importFile(at source: URL, name: String? = nil) async throws -> MediaItem {
        let id = UUID()
        let ext = source.pathExtension.isEmpty ? "mov" : source.pathExtension.lowercased()
        let fileName = id.uuidString + "." + ext
        let target = folder.appendingPathComponent(fileName)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: target)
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
            else { throw ImportFailure.unreadable }
            // Orientations 5–8 are turned a quarter: the picture is shown upright, so its sides swap.
            if let o = props[kCGImagePropertyOrientation] as? Int, o >= 5 { swap(&w, &h) }
            return MediaItem(id: id, name: name, kind: .image, fileName: url.lastPathComponent, duration: .zero, width: w, height: h)
        }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let duration = try await asset.load(.duration)
        let video = try await asset.loadTracks(withMediaType: .video).first
        let audio = try await asset.loadTracks(withMediaType: .audio).first
        guard duration.isNumeric, duration > .zero, video != nil || audio != nil else { throw ImportFailure.unreadable }
        var item = MediaItem(id: id, name: name, kind: video != nil ? .video : .audio, fileName: url.lastPathComponent,
                             duration: Time(duration), hasAudio: audio != nil)
        if let video {
            let (size, transform, rate) = try await video.load(.naturalSize, .preferredTransform, .nominalFrameRate)
            let upright = size.applying(transform)
            item.width = Int(abs(upright.width).rounded()); item.height = Int(abs(upright.height).rounded())
            if rate > 0 { item.frameRate = MediaLibrary.frameRate(rate) }
        }
        return item
    }

    static func frameRate(_ fps: Float) -> FrameRate {
        let known: [FrameRate] = [.ntsc24, .fps24, .fps25, .ntsc30, .fps30, .fps50, .ntsc60, .fps60, FrameRate(120), FrameRate(240)]
        if let match = known.first(where: { abs($0.framesPerSecond - Double(fps)) < 0.005 }) { return match }
        return FrameRate(Int64((Double(fps) * 1000).rounded()), 1000)
    }
}
