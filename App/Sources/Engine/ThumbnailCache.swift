import AVFoundation
import Combine
import CoreGraphics
import EditorCore

/// Small pictures of media files for the timeline and Project panel. Main thread only.
final class ThumbnailCache {
    static let step = ThumbnailSample.step
    private static let height: CGFloat = 240

    struct Frame: Hashable {
        enum Source: Hashable {
            case photo(MediaFileIdentity?, animated: Bool)
            case video(UUID?)
        }

        let id: UUID
        let name: String
        let source: Source
        let time: Time
        let exact: Bool

        var generatorKey: GeneratorKey? {
            guard case .video(let load) = source else { return nil }
            return GeneratorKey(id: id, name: name, load: load, exact: exact)
        }
    }

    private final class CacheKey: NSObject {
        let frame: Frame
        init(_ frame: Frame) { self.frame = frame }
        override var hash: Int { frame.hashValue }
        override func isEqual(_ object: Any?) -> Bool { (object as? CacheKey)?.frame == frame }
    }

    struct GeneratorKey: Hashable {
        let id: UUID
        let name: String
        let load: UUID?
        let exact: Bool
    }

    private typealias Requests = ThumbnailQueue<Frame, CGImage>
    private let requests = Requests()
    private let library: MediaLibrary
    private let background: BackgroundWork
    private let cache = NSCache<CacheKey, CGImage>()
    private let photos = DispatchQueue(label: "editor.thumbnails", qos: .utility)
    private var generators: [GeneratorKey: (used: UInt64, generator: AVAssetImageGenerator)] = [:]
    private var clock: UInt64 = 0
    private var pumping = false
    private var waitingForCooling = false

    init(library: MediaLibrary, background: BackgroundWork = .shared) {
        self.library = library
        self.background = background
        // A 240-pixel-high picture of a wide video is about 400 KB.
        cache.countLimit = 600
        cache.totalCostLimit = CacheBudget.device.thumbnails
    }

    /// The UI can use this as a view identity. Never hit the file system to
    /// ask for an identity on the scroll path.
    func frame(for item: MediaItem, at time: Time, exact: Bool = false) -> Frame? {
        switch item.kind {
        case .image:
            let revision = library.photoRevision(item.fileName)
            return Frame(id: item.id, name: item.fileName, source: .photo(revision, animated: item.animation?.isAnimated == true),
                         time: .zero, exact: false)
        case .video:
            let sample = ThumbnailSample(time, exact: exact)
            let at = item.duration > .zero ? min(sample.time, item.duration - Time(flicks: 1)) : sample.time
            return Frame(id: item.id, name: item.fileName, source: .video(library.entry(item.id)?.loadID),
                         time: at, exact: exact)
        default:
            return nil
        }
    }

    /// Used by project covers and other requests that must finish. A hit is
    /// returned synchronously. Otherwise completion runs once, even on reset.
    @discardableResult
    func image(for item: MediaItem, at time: Time, exact: Bool = false,
               completion: @escaping (CGImage?) -> Void) -> CGImage? {
        guard let frame = frame(for: item, at: time, exact: exact) else {
            DispatchQueue.main.async { completion(nil) }
            return nil
        }
        if let made = cache.object(forKey: CacheKey(frame)) { return made }
        requests.add(frame, callback: completion)
        pump()
        return nil
    }

    /// A visible tile or a trim handle can leave without cancelling another
    /// consumer of the same frame. A cache hit calls receive immediately.
    func observe(_ frame: Frame, interactive: Bool = false, receive: @escaping (CGImage?) -> Void) -> AnyCancellable? {
        if let made = cache.object(forKey: CacheKey(frame)) {
            receive(made)
            return nil
        }
        let ticket = requests.add(frame, interactive: interactive, callback: receive)
        pump()
        return AnyCancellable { [weak self] in
            if Thread.isMainThread { self?.requests.cancel(ticket) }
            else { DispatchQueue.main.async { self?.requests.cancel(ticket) } }
        }
    }

    /// A hot device needs one wake-up for this cache, regardless of how
    /// many tiles have scrolled on and off the screen in the meantime.
    private func pump() {
        guard !pumping, !waitingForCooling else { return }
        pumping = true
        defer { pumping = false }
        while requests.canStart {
            if background.isPaused {
                waitingForCooling = true
                background.whenAllowed { [weak self] in
                    DispatchQueue.main.async { [weak self] in
                        self?.waitingForCooling = false
                        self?.pump()
                    }
                }
                return
            }
            guard let job = requests.start() else { break }
            make(job)
        }
    }

    private func make(_ job: Requests.Job) {
        let frame = job.key
        let url = library.folder.appendingPathComponent(frame.name)
        switch frame.source {
        case .photo(let revision, let animated):
            photos.async { [weak self] in
                let before = MediaFileIdentity.readOnWorker(url)
                var picture: CGImage?
                if before != nil && (revision == nil || revision == before) {
                    picture = StillImage.decode(url, side: Int(ThumbnailCache.height * 2), animated: animated)
                    if before != MediaFileIdentity.readOnWorker(url) { picture = nil }
                }
                let result = picture
                DispatchQueue.main.async { [weak self] in self?.finish(job, result) }
            }
        case .video(let load):
            let entry = library.entry(frame.id)
            guard entry?.loadID == load,
                  entry == nil || entry?.asset.url.standardizedFileURL == url.standardizedFileURL,
                  let key = frame.generatorKey else {
                DispatchQueue.main.async { [weak self] in self?.finish(job, nil) }
                return
            }
            let decoder = generator(for: key, entry: entry, url: url)
            decoder.generateCGImageAsynchronously(for: frame.time.cm) { [weak self] picture, _, _ in
                DispatchQueue.main.async { [weak self] in self?.finish(job, picture) }
            }
        }
    }

    func removeAll() {
        let callbacks = requests.removeAll()
        generators.values.forEach { $0.generator.cancelAllCGImageGeneration() }
        generators.removeAll()
        cache.removeAllObjects()
        callbacks.forEach { $0(nil) }
    }

    /// A memory warning drops pictures and idle decoders. Work that has
    /// not yet started does not need to hold a generator open.
    func trim() {
        cache.removeAllObjects()
        trimGenerators(to: 0)
    }

    private func trimGenerators(to count: Int) {
        guard generators.count > count else { return }
        let busy = Set(requests.active.compactMap(\.generatorKey))
        let idle = generators.filter { !busy.contains($0.key) }.sorted { $0.value.used < $1.value.used }
        for (key, slot) in idle.prefix(generators.count - count) {
            slot.generator.cancelAllCGImageGeneration()
            generators[key] = nil
        }
    }

    private func generator(for key: GeneratorKey, entry: MediaLibrary.Loaded?, url: URL) -> AVAssetImageGenerator {
        clock &+= 1
        if let existing = generators[key] {
            generators[key]?.used = clock
            return existing.generator
        }
        trimGenerators(to: 7)
        let asset: AVAsset = entry?.asset ?? AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: Self.height * 4, height: Self.height)
        // Never change tolerance on a generator with outstanding requests.
        generator.requestedTimeToleranceBefore = key.exact ? .zero : Self.step.cm
        generator.requestedTimeToleranceAfter = key.exact ? .zero : Self.step.cm
        generators[key] = (clock, generator)
        return generator
    }

    private func finish(_ job: Requests.Job, _ picture: CGImage?) {
        guard let callbacks = requests.finish(job) else { return }
        let frame = job.key
        let current: Bool
        switch frame.source {
        case .video(let load): current = library.entry(frame.id)?.loadID == load
        case .photo(let revision, _): current = library.photoRevision(frame.name) == revision
        }
        let result = current ? picture : nil
        if let result {
            cache.setObject(result, forKey: CacheKey(frame), cost: result.bytesPerRow * result.height)
        }
        callbacks.forEach { $0(result) }
        pump()
    }
}
