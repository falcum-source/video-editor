import AVFoundation
import EditorCore
import Foundation

struct SubjectStillSource: Sendable {
    let projectID: UUID
    let path: [UUID]
    let clip: Clip
    let item: MediaItem
    let time: Time
    let url: URL
    let revision: MediaFileIdentity
    let load: UUID?

    @MainActor
    func current(in model: EditorModel) -> Bool {
        guard !Task.isCancelled, model.isOpen, !model.isDragging, !model.isImporting,
              !model.isRecordingVoiceOver, !model.exporter.isExporting, !model.player.isPlaying,
              model.rootProject.id == projectID, model.timelinePath == path,
              model.player.time == time, model.selectedClip == clip,
              model.project.mediaItem(item.id) == item, !model.isGone else { return false }
        if item.kind == .image { return true }
        guard let entry = model.library.entry(item.id) else { return false }
        return entry.loadID == load && entry.fileIdentity == revision
            && entry.asset.url.standardizedFileURL == url.standardizedFileURL
    }

    /// Keep encoding, staging and disk checks off the main actor. The
    /// image passed here is the very CGImage reviewed on the checkerboard.
    func stage(_ image: CGImage, in library: MediaLibrary) async throws -> MediaLibrary.Staged {
        try Task.checkCancellation()
        guard MediaFileIdentity.readOnWorker(url) == revision else { throw SubjectStillError.changed }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: temp) }
        try StillRenderer.write(image, format: .png, quality: 1, to: temp)
        try Task.checkCancellation()
        let staged = try await library.stageImport(at: temp, name: item.name + " cutout", moving: true)
        guard !Task.isCancelled, staged.item.width == item.width, staged.item.height == item.height,
              MediaFileIdentity.readOnWorker(library.url(staged.item)) == staged.revision,
              MediaFileIdentity.readOnWorker(url) == revision else {
            library.discard(staged)
            throw SubjectStillError.changed
        }
        return staged
    }
}

extension EditorModel {
    @MainActor
    func subjectStillSource(_ clip: Clip, at time: Time) async throws -> SubjectStillSource {
        guard let item = project.mediaItem(clip.mediaID),
              SubjectStillPolicy.restriction(clip, item: item, at: time) == nil else {
            throw SubjectStillError.unreadable
        }
        let url = library.url(item)
        let id = rootProject.id, path = timelinePath
        let load = library.entry(item.id)?.loadID
        let photos = library.pictureRevisions
        let file = await Task.detached(priority: .userInitiated) { () -> MediaFileIdentity? in
            guard let original = MediaFileIdentity.readOnWorker(url),
                  item.kind != .image || photos.matches(url, named: item.fileName) else { return nil }
            return original
        }.value
        guard let file else { throw SubjectStillError.changed }
        let source = SubjectStillSource(projectID: id, path: path, clip: clip, item: item, time: time,
                                        url: url, revision: file, load: load)
        guard source.current(in: self) else { throw SubjectStillError.changed }
        return source
    }

    @MainActor
    func addSubjectStill(_ image: CGImage, source: SubjectStillSource) async throws -> Bool {
        guard source.current(in: self) else { throw SubjectStillError.changed }
        let staged = try await source.stage(image, in: library)
        guard source.current(in: self), ownsSavedSource(),
              editProject("Add cutout", { $0.media.append(staged.item) }) else {
            library.discard(staged)
            throw SubjectStillError.changed
        }
        // A failed save leaves the ordinary undoable edit in the project.
        return saveNow()
    }
}
