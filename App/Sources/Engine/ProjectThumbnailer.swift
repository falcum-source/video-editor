import AVFoundation
import CoreGraphics
import Darwin
import EditorCore
import ImageIO
import UniformTypeIdentifiers

extension Project {
    /// A raw still skips every mask. The same recording can appear in
    /// another sequence or on a different, otherwise unmasked strip.
    var requiresMaskedCover: Bool {
        func usesMasks(_ tracks: [Track]) -> Bool {
            tracks.contains { track in
                track.kind == .video && track.clips.contains { !$0.masks.isEmpty }
            }
        }
        return usesMasks(tracks) || nested.contains { usesMasks($0.tracks) }
    }
}

/// Makes the picture the projects list shows for a project (`thumbnail.jpg` in its folder): the frame at the
/// playhead, drawn as the preview draws it (effects, colour, titles), about 480 pixels wide. Made a little after
/// a save, so a burst of edits makes one picture. Used from the main thread.
final class ProjectThumbnailer {
    static let width: CGFloat = 480
    /// How long after the last save the picture is made.
    static let delay: TimeInterval = 2

    private var pending: [UUID: DispatchWorkItem] = [:]
    private var making: [UUID: Task<Void, Never>] = [:]

    /// Makes the open project's picture `delay` seconds from now, unless it is saved again first.
    func schedule(_ model: EditorModel) {
        // A save can return to Home before the deferred render runs.
        let project = model.rootProject
        if project.requiresMaskedCover { removeCover(project.id, from: model.store) }
        enqueue(model)
    }

    private func removeCover(_ id: UUID, from store: ProjectStore) {
        let url = store.thumbnailURL(id)
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
            store.thumbnailChanged(id)
        }
    }

    private func enqueue(_ model: EditorModel) {
        let id = model.rootProject.id
        pending[id]?.cancel()
        // Keeps hold of the model: a project closed right after an edit still gets its picture.
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // Drawing a frame of the timeline uses the decoders and the graphics chip the preview is playing with:
            // it waits until playing stops (or the project is closed, `flush`).
            if model.player.isPlaying {
                self.enqueue(model)
                return
            }
            self.pending[id] = nil
            Task { @MainActor in await self.make(model) }
        }
        pending[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + ProjectThumbnailer.delay, execute: work)
    }

    /// Makes the picture now when one is waiting or there is none yet (a project being closed).
    @MainActor
    func flush(_ model: EditorModel) async {
        let id = model.rootProject.id
        let waiting = pending.removeValue(forKey: id)
        waiting?.cancel()
        guard !model.rootProject.isEmpty || waiting != nil else { return }
        if waiting == nil {
            guard let source = model.store.coverSource(id) else { return }
            let exists = await Task.detached(priority: .utility) {
                source.project.requiresMaskedCover ? source.verifiedJPEG() != nil
                    : MediaFileIdentity.readOnWorker(source.jpeg) != nil
            }.value
            guard !exists, !Task.isCancelled, model.rootProject == source.project else { return }
        }
        await make(model)
    }

    /// Forgets a project (it was deleted): nothing more is made for it.
    func cancel(_ id: UUID) {
        pending.removeValue(forKey: id)?.cancel()
        making.removeValue(forKey: id)?.cancel()
    }

    @MainActor
    func make(_ model: EditorModel) async {
        let id = model.rootProject.id
        // One at a time per project; a newer request takes over from an older one.
        making[id]?.cancel()
        let task = Task { @MainActor in await self.render(model) }
        making[id] = task
        await task.value
        if making[id] == task { making[id] = nil }
    }

    @MainActor
    private func render(_ model: EditorModel) async {
        let store = model.store, project = model.rootProject, id = project.id
        let url = store.thumbnailURL(id)
        guard !Task.isCancelled, let source = store.coverSource(id), source.project == project else { return }
        // Never keep the old JPEG when the last visible clip is switched off.
        let visible = project.videoTracks.filter { !$0.hidden }.flatMap(\.clips).filter(\.isEnabled)
        guard !visible.isEmpty else {
            removeCover(id, from: store)
            return
        }
        // Fail closed if the composition, image generator or JPEG writer
        // fails. A previous editor's pending render must never restore it.
        let masked = project.requiresMaskedCover
        if masked { removeCover(id, from: store) }
        let opened = masked ? model.library.pictureRevisions : nil
        let binding = await Task.detached(priority: .utility) { source.binding(opened: opened) }.value
        guard let binding, !Task.isCancelled, model.rootProject == project else { return }
        var picture: CGImage?
        // The media must be open for the timeline to be drawn; a project closed before it opened has only the
        // first clip's own picture.
        if model.isOpen, let built = CompositionBuilder.build(project, library: model.library, filler: model.filler) {
            picture = await ProjectThumbnailer.frame(of: built, at: ProjectThumbnailer.time(in: project,
                                                                                            playhead: model.player.time),
                                                     settings: project.settings, exact: masked)
        }
        if picture == nil, !masked { picture = await firstClipPicture(model, project: project, clips: visible) }
        guard !Task.isCancelled, let picture, store.contains(id), model.rootProject == project else { return }
        // Encode off the main thread. A newer render can remove the old cover while this
        // one is writing. Only publish the finished JPEG if this is still the current edit.
        let staged = url.deletingLastPathComponent().appendingPathComponent(".thumbnail-" + UUID().uuidString)
        let written = await Task.detached(priority: .utility) {
            guard let bytes = ProjectThumbnailer.jpegData(picture),
                  source.prepare(bytes, expected: binding) else { return false }
            do { try ProjectStore.write(bytes, to: staged); return true }
            catch { return false }
        }.value
        guard written else { return }
        guard !Task.isCancelled, store.coverSource(id)?.revision == source.revision, model.rootProject == project,
              Darwin.rename(staged.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: staged)
            return
        }
        store.thumbnailChanged(id)
    }

    /// The playhead, or 1 s in when it is at the start (often black) or past the end.
    static func time(in project: Project, playhead: Time) -> Time {
        let rate = project.settings.frameRate
        let last = max(.zero, project.duration - rate.frame)
        let wanted = playhead > .zero && playhead <= last ? playhead : Time(seconds: 1)
        return rate.floor(wanted.clamped(.zero, last))
    }

    private static func frame(of built: BuiltTimeline, at time: Time, settings: ProjectSettings, exact: Bool) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: built.composition)
        // The project's own compositor, so effects, colour, masks and titles show as in the preview.
        generator.videoComposition = built.videoComposition
        let aspect = CGFloat(max(1, settings.height)) / CGFloat(max(1, settings.width))
        generator.maximumSize = CGSize(width: width, height: (width * aspect).rounded())
        // A neighbouring frame may have a different mask or no blur at all.
        let tolerance = exact ? CMTime.zero : settings.frameRate.frame.cm
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        return try? await generator.image(at: time.cm).image
    }

    /// The picture of the first clip that has one (the timeline's thumbnails), when the timeline can't be drawn.
    @MainActor
    private func firstClipPicture(_ model: EditorModel, project: Project, clips: [Clip]) async -> CGImage? {
        for clip in clips.sorted(by: { $0.start < $1.start }) {
            guard let item = project.mediaItem(clip.mediaID), item.kind == .video || item.kind == .image else { continue }
            let picture: CGImage? = await withCheckedContinuation { done in
                let ready = model.thumbnails.image(for: item, at: clip.sourceStart) { done.resume(returning: $0) }
                // Returned at once: the completion is never called.
                if let ready { done.resume(returning: ready) }
            }
            if let picture { return picture }
        }
        return nil
    }

    private static func jpegData(_ picture: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString,
                                                                 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, picture,
                                   [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
