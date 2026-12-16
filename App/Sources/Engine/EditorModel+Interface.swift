import Combine
import EditorCore
import SwiftUI
import UIKit

// What the screens asked for (pull requests #1 and #3): playback, the preview, thumbnails and how the app starts,
// without the screens touching AVFoundation or the files themselves.
extension EditorModel {
    /// Invalidate derived views on edits (including drag boundaries), without
    /// comparing project snapshots or following the playhead.
    var editorTimelineChanges: AnyPublisher<Void, Never> {
        $history.dropFirst().map { _ in () }.eraseToAnyPublisher()
    }

    /// The editor the app opened with before the projects list (kept while the screens still start this way; the
    /// list's way is `AppSession.launch(demo:)`). With `demo` (the launch argument `-demo`): a sample project in a store of its
    /// own in a new temporary folder, so nothing the user made is read or changed. Otherwise the project saved most
    /// recently, or a new one when there is none. If the sample can't be made, an empty project, with `message`
    /// saying why.
    @MainActor
    static func initialEditor(demo: Bool) async -> EditorModel {
        if demo {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("Demo-" + UUID().uuidString, isDirectory: true)
            let store = ProjectStore(root: root)
            do {
                let project = try await SampleMedia.makeDemoProject(in: store)
                store.reload()
                return EditorModel(project: project, store: store)
            } catch {
                let model = EditorModel(project: Project(name: "Demo"), store: store)
                model.message = "Couldn't make the sample project: \(error.localizedDescription)"
                return model
            }
        }
        let store = ProjectStore.shared
        store.reload()
        if let latest = store.summaries.first, let project = try? store.open(latest.id) {
            return EditorModel(project: project, store: store)
        }
        if let made = try? store.create(name: "Untitled") { return EditorModel(project: made, store: store) }
        // Couldn't even write a new project (the disk is full…): edit it anyway; saving says what is wrong.
        return EditorModel(project: Project(name: "Untitled"), store: store)
    }

    /// The preview picture, with no controls. Size and place it like any view.
    @MainActor
    var editorPreview: some View {
        PreviewSurface(player: player.player) { [weak engine = player] size in engine?.setViewPixelSize(size) }
    }

    /// Whether the timeline is playing. Observe `model.player` (an ObservableObject) to be told when it changes,
    /// together with `model.player.time`, the playhead.
    var editorIsPlaying: Bool { player.isPlaying }

    func editorPlay() { player.play() }

    /// Moves the playhead to a time without starting or stopping playback. Fast calls while scrubbing are fine:
    /// frames that can't be shown in time are skipped and the last one always lands.
    func editorSeek(_ time: Time) { player.seek(to: time) }

    /// As `editorSeek`, for a finger dragging the playhead or the timeline: while the finger moves faster than
    /// exact frames can be found, the picture may show a frame up to a quarter of a second from the playhead
    /// (`PlayerEngine.scrub`), so it keeps up; the exact frame is shown as soon as the drag slows or stops. The
    /// playhead itself is always exact. Use `editorSeek` for jumps (a tap, a marker, the arrow keys).
    func editorScrub(_ time: Time) { player.scrub(to: time) }

    /// A small picture of a media file at a time in that file (the clip's source time, not the timeline's), for
    /// the timeline's clips. Calls `completion` on the main queue: at once when it is ready, else when it is made
    /// (nil for a sound, or when it can't be made). Interior tiles share half-second samples. Cuts and freezes request exact frames.
    func timelineThumbnail(for item: MediaItem, at time: Time, exact: Bool = false, completion: @escaping (UIImage?) -> Void) {
        let ready = thumbnails.image(for: item, at: time, exact: exact) { image in
            completion(image.map { UIImage(cgImage: $0) })
        }
        if let ready {
            let image = UIImage(cgImage: ready)
            if Thread.isMainThread { completion(image) } else { DispatchQueue.main.async { completion(image) } }
        }
    }

    /// Only visible tiles subscribe. A project cover uses timelineThumbnail
    /// above because its awaiting continuation must always be resumed.
    func visibleThumbnail(_ frame: ThumbnailCache.Frame, interactive: Bool = false,
                          receive: @escaping (UIImage?) -> Void) -> AnyCancellable? {
        thumbnails.observe(frame, interactive: interactive) { picture in
            receive(picture.map { UIImage(cgImage: $0) })
        }
    }
}
