import CryptoKit
import EditorCore
import Foundation

/// Home uses only the store's already decoded snapshot. A backup, an older
/// app, or a duplicate may include a raw JPEG even for a masked project.
/// The 32-byte receipt is local to this installation and outside the archive.
struct ProjectCoverSource: Sendable {
    let project: Project
    let revision: MediaFileIdentity
    let file: URL
    let jpeg: URL
    let reviews: RecordingReviews

    var receipt: URL { reviews.file.deletingPathExtension().appendingPathExtension("cover") }
    var current: Bool { MediaFileIdentity.readOnWorker(file) == revision }

    /// Include the original source even if a proxy is being displayed.
    /// Build this on a worker before and after rendering, never per frame.
    func binding(opened: PictureRevisions? = nil) -> Data? {
        guard current else { return nil }
        var masked = Set<UUID>()
        var tracked = Set<UUID>()
        func include(_ tracks: [Track]) {
            for track in tracks where track.kind == .video {
                for clip in track.clips where !clip.masks.isEmpty {
                    masked.insert(clip.mediaID)
                    if clip.masks.contains(where: \.hasTrackedRedaction) { tracked.insert(clip.mediaID) }
                }
            }
        }
        include(project.tracks)
        for sequence in project.nested { include(sequence.tracks) }
        guard !masked.isEmpty else { return Data() }

        let folder = file.deletingLastPathComponent().appendingPathComponent("Media")
        let reviewed = tracked.isEmpty ? nil : reviews.read()
        var token = "cover-v1/\(project.id)/\(revision.renderToken)"
        for item in project.media where masked.contains(item.id) && (item.kind == .video || item.kind == .image) {
            let source = RecordingReviews.Source(item, .picture)
            guard let identity = source.current(in: folder) else { return nil }
            if let opened, !opened.matches(item, revision: identity) { return nil }
            if item.kind == .video, tracked.contains(item.id),
               reviewed?.permits(source, identity.renderToken) != true { return nil }
            token += "/\(item.id)/\(identity.renderToken)"
        }
        return Data(token.utf8)
    }

    /// Bind the bytes that ImageIO actually decodes, not a pathname it
    /// must reopen after validation. Invalid or missing evidence fails shut.
    func verifiedJPEG() -> Data? {
        guard let identity = MediaFileIdentity.readOnWorker(jpeg), identity.byteCount <= 8 << 20,
              let binding = binding(), let bytes = try? Data(contentsOf: jpeg),
              identity == MediaFileIdentity.readOnWorker(jpeg) else { return nil }
        if !binding.isEmpty {
            guard MediaFileIdentity.readOnWorker(receipt)?.byteCount == 32,
                  let saved = try? Data(contentsOf: receipt), saved == Self.digest(binding, bytes) else { return nil }
        }
        return current ? bytes : nil
    }

    func prepare(_ bytes: Data, expected: Data) -> Bool {
        guard binding() == expected else { return false }
        guard !expected.isEmpty else { return true }
        do {
            try FileManager.default.createDirectory(at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.digest(expected, bytes).write(to: receipt, options: .atomic)
            return true
        } catch { return false }
    }

    private static func digest(_ binding: Data, _ bytes: Data) -> Data {
        var hash = SHA256()
        hash.update(data: binding)
        hash.update(data: bytes)
        return Data(hash.finalize())
    }
}
