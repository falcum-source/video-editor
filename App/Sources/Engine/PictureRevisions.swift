import EditorCore
import Foundation

/// Immutable file revisions captured off-main on import and project open.
/// Comparing the snapshot by reference is constant time even during a drag.
final class PictureRevisions: Sendable {
    static let empty = PictureRevisions([:])
    private let files: [String: MediaFileIdentity]

    private let videoTokens: [UUID: String]

    init(_ files: [String: MediaFileIdentity], videos: [UUID: MediaFileIdentity] = [:]) {
        self.files = files
        videoTokens = videos.mapValues(\.renderToken)
    }

    func matches(_ url: URL, named name: String? = nil) -> Bool {
        guard let known = files[name ?? url.lastPathComponent] else { return false }
        return known == MediaFileIdentity.readOnWorker(url)
    }

    func matches(_ item: MediaItem, revision: MediaFileIdentity) -> Bool {
        item.kind == .video ? videoTokens[item.id] == revision.renderToken : files[item.fileName] == revision
    }

    func units(_ project: Project, settings: RenderCacheSettings,
               hashing: ((TimeRange) -> Bool)? = nil) -> [RenderUnit] {
        // Only this hash input has a revision suffix. Never save or open it.
        // The separator can't occur in a real filename. Units with unrelated
        // footage keep their hashes, even when a photo changes in place.
        var input = project
        if !files.isEmpty {
            for i in input.media.indices where input.media[i].kind == .image {
                if let identity = files[input.media[i].fileName] {
                    input.media[i].fileName += "\0photo-v1:" + identity.renderToken
                }
            }
        }
        // A video can be replaced at the same URL with the same duration and
        // dimensions. Use the opened original, even if the preview uses a proxy.
        for i in input.media.indices where input.media[i].kind == .video {
            let token = videoTokens[input.media[i].id] ?? "unverified"
            input.media[i].fileName += "\0video-v1:" + token
        }
        return RenderCachePlan.units(input, settings: settings, hashing: hashing)
    }
}
