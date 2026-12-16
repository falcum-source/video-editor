import EditorCore
import Foundation

/// Immutable file revisions captured off-main on import and project open.
/// Comparing the snapshot by reference is constant time even during a drag.
final class StillRevisions: Sendable {
    static let empty = StillRevisions([:])
    private let files: [String: MediaFileIdentity]

    init(_ files: [String: MediaFileIdentity]) { self.files = files }

    func matches(_ url: URL, named name: String? = nil) -> Bool {
        guard let known = files[name ?? url.lastPathComponent] else { return false }
        return known == MediaFileIdentity.readOnWorker(url)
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
        return RenderCachePlan.units(input, settings: settings, hashing: hashing)
    }
}
