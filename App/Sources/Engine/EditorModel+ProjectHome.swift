import EditorCore
import Foundation
import ImageIO
import UIKit

// What the projects list asks about any project on the device, open or not (`ProjectsView`, `ProjectCover`).
extension EditorModel {
    /// When the project was last saved, from its summary; nil if it isn't on the device.
    @MainActor
    func projectModifiedDate(_ id: UUID) -> Date? {
        store.summary(id)?.modified
    }

    /// A copy of a project with all its media, named "<name> copy", listed first. This model's own project is
    /// saved first, so the copy has its latest changes. Returns the copy (not opened).
    @MainActor
    func duplicateProject(_ id: UUID) async throws -> Project {
        if id == project.id, store.contains(id), !ownsSavedSource() || !saveNow() { throw AppSession.SessionError.unsaved }
        let copy = try store.duplicate(id)
        return try store.savedProject(copy.id) ?? store.open(copy.id)
    }

    /// The project's picture for the list, at most `size` (points) on its longer side: its `thumbnail.jpg`, read
    /// and shrunk off the main thread. Without one, the first video or picture clip's own frame (for a closed
    /// project too). nil for a project with nothing to show.
    @MainActor
    func projectThumbnail(_ id: UUID, size: CGSize) async -> UIImage? {
        let scale = max(1, UITraitCollection.current.displayScale)
        let longest = Int((max(size.width, size.height) * scale).rounded(.up))
        guard let summary = store.summary(id), let source = store.coverSource(id) else { return nil }
        let saved = await Task.detached(priority: .utility) { () -> CGImage? in
            guard let bytes = source.verifiedJPEG() else { return nil }
            let image = EditorModel.downsampledImage(bytes, maxPixels: max(1, longest))
            return source.current ? image : nil
        }.value
        guard !Task.isCancelled, store.summary(id) == summary,
              store.coverSource(id)?.revision == source.revision else { return nil }
        if id == rootProject.id, rootProject.requiresMaskedCover, rootProject != source.project { return nil }
        if let saved { return UIImage(cgImage: saved) }
        guard !source.project.requiresMaskedCover, await MediaFileIdentity.read(source.file) == source.revision else { return nil }
        let image: UIImage?
        if id == project.id {
            guard !rootProject.requiresMaskedCover else { return nil }
            image = await openProjectPicture()
            guard !rootProject.requiresMaskedCover else { return nil }
        } else {
            image = await closedProjectPicture(source.project)
        }
        guard !Task.isCancelled, await MediaFileIdentity.read(source.file) == source.revision,
              store.coverSource(id)?.revision == source.revision else { return nil }
        return image
    }

    /// The open project: the first clip of the first shown video track that has a picture, from the timeline's
    /// thumbnails.
    @MainActor
    private func openProjectPicture() async -> UIImage? {
        for track in project.tracks where track.kind == .video && !track.hidden {
            guard let clip = track.clips.first, let item = project.mediaItem(clip.mediaID),
                  item.kind == .video || item.kind == .image else { continue }
            return await withCheckedContinuation { result in
                timelineThumbnail(for: item, at: clip.sourceStart) { result.resume(returning: $0) }
            }
        }
        return nil
    }

    /// A project that isn't open (no picture made yet, e.g. one saved by an older version): the earliest video or
    /// picture clip's frame, read from that project's own media folder.
    @MainActor
    private func closedProjectPicture(_ other: Project) async -> UIImage? {
        let id = other.id
        let clips = other.videoTracks.filter { !$0.hidden }.flatMap(\.clips).sorted { $0.start < $1.start }
        guard let clip = clips.first(where: {
            guard let item = other.mediaItem($0.mediaID) else { return false }
            return (item.kind == .video || item.kind == .image) && !item.fileName.isEmpty
        }), let item = other.mediaItem(clip.mediaID) else { return nil }
        let cache = ThumbnailCache(library: MediaLibrary(folder: store.mediaFolder(id)))
        let picture: CGImage? = await withCheckedContinuation { done in
            let ready = cache.image(for: item, at: clip.sourceStart) { done.resume(returning: $0) }
            // Returned at once: the completion is never called.
            if let ready { done.resume(returning: ready) }
        }
        // Kept until here: the cache only calls back while it is alive. Then its file reader is let go.
        cache.removeAll()
        return picture.map { UIImage(cgImage: $0) }
    }

    /// The verified image shrunk to at most `maxPixels` on its longer side, turned upright; nil without a file.
    private static func downsampledImage(_ bytes: Data, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
