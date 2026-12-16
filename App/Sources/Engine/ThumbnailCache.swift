import AVFoundation
import CoreGraphics
import EditorCore

/// Small pictures of media files for the timeline's clips. Used from the main thread.
final class ThumbnailCache {
    /// Thumbnails are made at whole multiples of this, so zooming and scrolling reuse them.
    static let step = Time(flicks: Time.perSecond / 2)

    private static let height: CGFloat = 240

    private let library: MediaLibrary
    private let cache = NSCache<NSString, CGImage>()
    private let queue = DispatchQueue(label: "editor.thumbnails", qos: .utility)
    // Only touched on the main thread.
    private var generators: [UUID: (source: UUID?, name: String, generator: AVAssetImageGenerator)] = [:]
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
    func image(for item: MediaItem, at time: Time, completion: @escaping (CGImage?) -> Void) -> CGImage? {
        // Sound, titles, adjustment layers and nested sequences have no picture here (a title's clip shows its words).
        if item.kind != .video && item.kind != .image {
            DispatchQueue.main.async { completion(nil) }
            return nil
        }
        let index: Int64 = item.kind == .image ? 0 : max(0, time.flicks / ThumbnailCache.step.flicks)
        let source = item.kind == .video ? library.entry(item.id)?.loadID : nil
        let key = "\(item.id.uuidString)#\(index)#\(generation)#\(source?.uuidString ?? "")#\(item.fileName)"
        if let made = cache.object(forKey: key as NSString) { return made }
        if var others = waiting[key] {
            others.append(completion)
            waiting[key] = others
            return nil
        }
        waiting[key] = [completion]

        // While the device is hot, pictures are made once it has cooled down (PerformanceMonitor.swift).
        BackgroundWork.shared.whenAllowed { [weak self] in
            if Thread.isMainThread {
                self?.make(item, index: index, key: key, source: source)
            } else {
                DispatchQueue.main.async { self?.make(item, index: index, key: key, source: source) }
            }
        }
        return nil
    }

    private func make(_ item: MediaItem, index: Int64, key: String, source: UUID?) {
        guard waiting[key] != nil else { return }
        if item.kind == .image {
            let url = library.url(item)
            let animated = item.animation?.isAnimated == true
            queue.async { [weak self] in
                let picture = StillImage.decode(url, side: Int(ThumbnailCache.height * 2), animated: animated)
                DispatchQueue.main.async { self?.finish(key, picture) }
            }
            return
        }

        var at = Time(flicks: index * ThumbnailCache.step.flicks)
        // The step past the last frame has nothing to show: the file's last moment instead.
        if item.duration > .zero, at >= item.duration {
            at = max(.zero, item.duration - Time(flicks: Time.perSecond / 100))
        }
        // A deferred request can resume after relink or Undo. Never decode
        // a different recording under the requested file's cache key.
        let entry = library.entry(item.id)
        guard entry?.loadID == source,
              entry == nil || entry?.asset.url.standardizedFileURL == library.url(item).standardizedFileURL else {
            finish(key, nil)
            return
        }
        generator(for: item, entry: entry).generateCGImageAsynchronously(for: at.cm) { [weak self] picture, _, _ in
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
        for (id, slot) in generators where !busy.contains(id.uuidString) {
            slot.generator.cancelAllCGImageGeneration()
            generators[id] = nil
        }
    }

    private func generator(for item: MediaItem, entry: MediaLibrary.Loaded?) -> AVAssetImageGenerator {
        if let made = generators[item.id] {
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
        generator.requestedTimeToleranceBefore = ThumbnailCache.step.cm
        generator.requestedTimeToleranceAfter = ThumbnailCache.step.cm
        generators[item.id] = (entry?.loadID, item.fileName, generator)
        return generator
    }

    private func finish(_ key: String, _ picture: CGImage?) {
        guard let callbacks = waiting.removeValue(forKey: key) else { return }
        if let picture = picture { cache.setObject(picture, forKey: key as NSString, cost: picture.bytesPerRow * picture.height) }
        for callback in callbacks { callback(picture) }
    }
}
