import AVFoundation
import EditorCore
import Foundation

/// The render cache's files: `Library/Caches/Render/<project id>/<unit hash>.mov`, for the whole app. Never in the
/// project's folder, so they aren't backed up or copied with a duplicate, and the system may clear them when the
/// device is short of space (they are made again). A file is written as `<hash>.partial.mov` and renamed when done;
/// a partial one found later was cut short and is removed. Which files were used last is their modification date.
final class RenderCacheStore: @unchecked Sendable {
    static let sharedRoot: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("Render", isDirectory: true)
    }()

    static let fileExtension = "mov"
    private static let partialSuffix = ".partial"

    let root: URL
    /// This project's files.
    let folder: URL

    init(projectID: UUID, root: URL = RenderCacheStore.sharedRoot) {
        self.root = root
        folder = root.appendingPathComponent(projectID.uuidString, isDirectory: true)
    }

    func url(for hash: String) -> URL { folder.appendingPathComponent(hash).appendingPathExtension(Self.fileExtension) }
    func partialURL(for hash: String) -> URL {
        folder.appendingPathComponent(hash + Self.partialSuffix).appendingPathExtension(Self.fileExtension)
    }

    /// The hashes of this project's finished files. Partial files left by a render that was cut short go.
    func hashesOnDisk() -> Set<String> {
        let files = FileManager.default
        guard let names = try? files.contentsOfDirectory(atPath: folder.path) else { return [] }
        var out: Set<String> = []
        for name in names where name.hasSuffix("." + Self.fileExtension) {
            let stem = String(name.dropLast(Self.fileExtension.count + 1))
            if stem.hasSuffix(Self.partialSuffix) {
                try? files.removeItem(at: folder.appendingPathComponent(name))
            } else if stem.count == 64 {
                out.insert(stem)
            }
        }
        return out
    }

    /// Opens a finished file for playing. The controller checks the request is current before deleting a bad file.
    func open(_ hash: String) async -> RenderedFile? {
        let url = url(for: hash)
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let (range, transform) = try? await track.load(.timeRange, .preferredTransform),
              range.duration.isNumeric, range.duration > .zero else {
            return nil
        }
        return RenderedFile(asset: asset, video: track, range: range, preferredTransform: transform)
    }

    /// Marks files as used now, for least-recently-used eviction.
    func markUsed(_ hashes: some Sequence<String>) {
        let now = Date()
        for hash in hashes {
            try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url(for: hash).path)
        }
    }

    func delete(_ hash: String) {
        try? FileManager.default.removeItem(at: url(for: hash))
        try? FileManager.default.removeItem(at: partialURL(for: hash))
    }

    /// Every file of this project.
    func deleteAll() {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Bytes this project's files take.
    var bytes: Int64 { RenderCacheStore.files(in: folder).reduce(0) { $0 + $1.bytes } }
    /// Bytes every project's files take.
    var totalBytes: Int64 { RenderCacheStore.files(in: root).reduce(0) { $0 + $1.bytes } }

    /// Deletes the files used longest ago (any project's) until the cache is at most `limit` bytes; never one of
    /// `keep` (this project's hashes). Returns this project's hashes that went.
    @discardableResult
    func evict(limit: Int64, keep: Set<String>) -> Set<String> {
        let all = RenderCacheStore.files(in: root)
        let kept = Set(keep.map { url(for: $0).standardizedFileURL.path })
        let gone = RenderCachePlan.evictions(all, limit: limit, keep: kept)
        var mine: Set<String> = []
        for path in gone {
            try? FileManager.default.removeItem(atPath: path)
            let url = URL(fileURLWithPath: path)
            if url.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path {
                mine.insert(url.deletingPathExtension().lastPathComponent)
            }
        }
        return mine
    }

    /// The finished files under a folder (any depth), by path.
    static func files(in folder: URL) -> [RenderFileInfo] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return [] }
        var out: [RenderFileInfo] = []
        for case let url as URL in walk where url.pathExtension == fileExtension {
            // Eviction from another project must never unlink a writer's active output.
            guard !url.deletingPathExtension().lastPathComponent.hasSuffix(partialSuffix) else { continue }
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            out.append(RenderFileInfo(id: url.standardizedFileURL.path, bytes: Int64(values.fileSize ?? 0),
                                      lastUsed: values.contentModificationDate ?? .distantPast))
        }
        return out
    }
}
