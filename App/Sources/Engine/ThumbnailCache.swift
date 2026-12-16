import AVFoundation
import CoreGraphics
import EditorCore

/// Small pictures of media files for the timeline's clips. Used from the main thread.
final class ThumbnailCache {
    /// Interior thumbnails use whole multiples of this, so zooming and scrolling reuse them.
    static let step = ThumbnailSample.step

    private static let height: CGFloat = 240

    private let library: MediaLibrary
    private let cache = NSCache<NSString, CGImage>()
    private let queue = DispatchQueue(label: "editor.thumbnails", qos: .utility)
    // Only touched on the main thread.
    private struct GeneratorKey: Hashable {
        let id: UUID
        let exact: Bool
    }
    private var generators: [GeneratorKey: (source: UUID?, name: String, generator: AVAssetImageGenerator)] = [:]
    private var generation = 0
    /// Who is waiting for each picture being made, so it is made once however often it is asked for.
    private var waiting: [String: [(CGImage?) -> Void]] = [:]

    init(library: MediaLibrary) {
        self.library = library
        // By bytes: a 240-pixel-high picture of a wide video is about 400 KB, so 600 of them could take 250 MB.
        cache.countLimit = 600
        cache.totalCostLimit = CacheBudget.device.thumbnails
    }

    /// A picture of a media file at a time in it (a picture file: any time). Returns it at once when it is
    /// already made; otherwise nil, and `completion` is called later on the main queue (nil if it can't be made).
    /// `completion` is not called when the picture is returned at once.
    @discardableResult
    func image(for item: MediaItem, at time: Time, exact: Bool = false, completion: @escaping (CGImage?) -> Void) -> CGImage? {
        // Sound, titles, adjustment layers and nested sequences have no picture here (a title's clip shows its words).
        if item.kind != .video && item.kind != .image {
            DispatchQueue.main.async { completion(nil) }
            return nil
        }
        let sample = item.kind == .image ? ThumbnailSample(.zero, exact: false) : ThumbnailSample(time, exact: exact)
        let source = item.kind == .video ? library.entry(item.id)?.loadID : nil
        let key = "\(item.id.uuidString)#\(sample.time.flicks)#\(sample.exact)#\(generation)#\(source?.uuidString ?? "")#\(item.fileName)"
        if let made = cache.object(forKey: key as NSString) { return made }
        if waiting[key] != nil {
            waiting[key]?.append(completion)
            return nil
        }
        waiting[key] = [completion]

        // While the device is hot, pictures are made once it has cooled down (PerformanceMonitor.swift).
        BackgroundWork.shared.whenAllowed { [weak self] in
            if Thread.isMainThread {
                self?.make(item, sample: sample, key: key, source: source)
            } else {
                DispatchQueue.main.async { self?.make(item, sample: sample, key: key, source: source) }
            }
        }
        return nil
    }

    private func make(_ item: MediaItem, sample: ThumbnailSample, key: String, source: UUID?) {
        guard waiting[key] != nil else { return }
        if item.kind == .image {
            let url = library.url(item)
            let animated = item.animation?.isAnimated == true
            queue.async { [weak self] in
                let picture = StillImage.decode(url, side: Int(ThumbnailCache.height * 2), animated: animated)
                DispatchQueue.main.async { [weak self] in self?.finish(key, picture) }
            }
            return
        }

        var at = sample.time
        // The step past the last frame has nothing to show: the file's last moment instead.
        if item.duration > .zero, at >= item.duration {
            at = max(.zero, item.duration - Time(flicks: 1))
        }
        // A deferred request can resume after relink or Undo. Never decode
        // a different recording under the requested file's cache key.
        let entry = library.entry(item.id)
        guard entry?.loadID == source,
              entry == nil || entry?.asset.url.standardizedFileURL == library.url(item).standardizedFileURL else {
            finish(key, nil)
            return
        }
        generator(for: item, entry: entry, exact: sample.exact).generateCGImageAsynchronously(for: at.cm) { [weak self] picture, _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.finish(key, self.library.entry(item.id)?.loadID == source ? picture : nil)
            }
        }
    }

    func removeAll() {
        for slot in generators.values { slot.generator.cancelAllCGImageGeneration() }
        generators.removeAll()
        cache.removeAllObjects()
        generation &+= 1
        let pending = waiting
        waiting.removeAll()
        for callbacks in pending.values { for callback in callbacks { callback(nil) } }
    }

    /// A memory warning: the pictures go (the timeline asks again for those it shows); the generators of files
    /// that aren't being read go too.
    func trim() {
        cache.removeAllObjects()
        let busy = Set(waiting.keys.compactMap { $0.split(separator: "#").first.map(String.init) })
        for (key, slot) in generators where !busy.contains(key.id.uuidString) {
            slot.generator.cancelAllCGImageGeneration()
            generators[key] = nil
        }
    }

    private func generator(for item: MediaItem, entry: MediaLibrary.Loaded?, exact: Bool) -> AVAssetImageGenerator {
        // Never change tolerance on a generator with outstanding requests.
        let key = GeneratorKey(id: item.id, exact: exact)
        if let made = generators[key] {
            if made.name == item.fileName && made.source == entry?.loadID { return made.generator }
            made.generator.cancelAllCGImageGeneration()
        }
        // The file the library already opened, when it has: no second reading of its tracks.
        let asset: AVAsset = entry?.asset ?? AVURLAsset(url: library.url(item))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        // Wide enough that only the height ever limits it.
        generator.maximumSize = CGSize(width: ThumbnailCache.height * 4, height: ThumbnailCache.height)
        // Room to use a key frame nearby: far quicker than decoding up to the exact frame.
        generator.requestedTimeToleranceBefore = exact ? .zero : ThumbnailCache.step.cm
        generator.requestedTimeToleranceAfter = exact ? .zero : ThumbnailCache.step.cm
        generators[key] = (entry?.loadID, item.fileName, generator)
        return generator
    }

    private func finish(_ key: String, _ picture: CGImage?) {
        guard let callbacks = waiting.removeValue(forKey: key) else { return }
        if let picture = picture { cache.setObject(picture, forKey: key as NSString, cost: picture.bytesPerRow * picture.height) }
        for callback in callbacks { callback(picture) }
    }
}
