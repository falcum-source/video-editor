import EditorCore
import Foundation

/// A composition checks a still on its first use, then reuses the same decoded
/// pixels. A new export or player item must revalidate even at the same URL.
final class StillTicket: @unchecked Sendable {
    private let lock = NSLock()
    enum State { case unchecked, verified(UUID), missing }
    private var state = State.unchecked
    var status: State { lock.withLock { state } }
    func update(_ result: State) { lock.withLock { state = result } }
}

/// The bitmap is immutable. NSCache handles hits concurrently, and only cold
/// decodes are serialized to avoid two copies of a large HEIC at once.
final class StillMemory<Bitmap>: @unchecked Sendable {
    final class Entry {
        let id = UUID()
        let bitmap: Bitmap
        let revision: MediaFileIdentity
        let side: Int

        init(_ bitmap: Bitmap, revision: MediaFileIdentity, side: Int) {
            self.bitmap = bitmap
            self.revision = revision
            self.side = side
        }
    }

    private let images = NSCache<NSURL, Entry>()
    private let decoding = NSLock()
    private let publication = NSLock()
    private var generation = 0

    init(bytes: Int) { images.totalCostLimit = bytes }

    func read(_ url: URL, side: Int, ticket: StillTicket,
              decode: () -> (bitmap: Bitmap, bytes: Int)?) -> Entry? {
        let key = url as NSURL
        switch ticket.status {
        case .missing: return nil
        case .verified(let id):
            if let hit = images.object(forKey: key), hit.side >= side, hit.id == id { return hit }
        case .unchecked: break
        }

        return decoding.withLock {
            let epoch = publication.withLock { generation }
            guard let revision = MediaFileIdentity.readOnWorker(url) else {
                // Missing media is retried by the next composition, never at frame rate.
                ticket.update(.missing)
                return nil
            }
            if let hit = images.object(forKey: key), hit.side >= side, hit.revision == revision {
                ticket.update(.verified(hit.id))
                return hit
            }
            images.removeObject(forKey: key)
            guard let made = decode(), revision == MediaFileIdentity.readOnWorker(url) else { return nil }
            let entry = Entry(made.bitmap, revision: revision, side: side)
            publication.withLock {
                // A memory warning never waits on ImageIO or refills the cache with in-flight work.
                guard generation == epoch else { return }
                // A zoomed final render can require a bitmap larger than the cache.
                // Give it the cache alone. Charging over the limit can cause immediate
                // eviction and another full decode on every output frame.
                let limit = images.totalCostLimit
                if made.bytes > limit { images.removeAllObjects() }
                images.setObject(entry, forKey: key, cost: min(limit, made.bytes))
            }
            ticket.update(.verified(entry.id))
            return entry
        }
    }

    func clear() {
        publication.withLock {
            generation &+= 1
            images.removeAllObjects()
        }
    }
}

enum StillDecode {
    /// Aim for two samples per output pixel. Keep room for a second still in
    /// transitions on preview, but never reduce below the canvas's long side.
    /// Final renders keep 2× zoom detail through DCI 4K. Above that, avoid
    /// requesting a 16K bitmap (1 GiB at four bytes per pixel) for an 8K export.
    static func side(canvas: Int, budget: Int, finalQuality: Bool) -> Int {
        let output = max(1, min(canvas, ExportResolution.maxSide))
        let target = min(ExportResolution.maxSide, output * 2)
        let limit = Int(sqrt(Double(max(0, budget)) / 8))
        return max(256, finalQuality ? target : max(output, min(target, limit)))
    }
}
