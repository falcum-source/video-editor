import EditorCore
import Foundation

// The render cache (like Premiere's "Render In to Out"): see RenderCache/ and Core's RenderCachePlan.swift.
// Screens observe `model.renderCache` (an ObservableObject) to redraw the bar and the progress.
extension EditorModel {
    /// The coloured bar over the timeline, in time order without holes: `.none` (light, plays live), `.unrendered`
    /// (heavy: may stutter; red), `.rendering`, `.rendered` (plays from its file; green).
    var renderStatus: [RenderBarSegment] { renderCache.bar }

    /// Renders the heavy stretches between the in and out marks (the whole timeline where a mark isn't set), in the
    /// background, the one at the playhead first.
    func renderInToOut() { renderCache.renderInToOut() }

    /// Renders every stretch with a picture, light ones too.
    func renderAll() { renderCache.renderAll() }

    /// Stops what `renderInToOut` / `renderAll` asked for. Finished files stay.
    func stopRendering() { renderCache.stop() }

    /// Whether heavy stretches are also rendered by themselves when nothing happens for a few seconds. A device
    /// setting, default `.off`.
    var autoRender: AutoRender {
        get { renderCache.auto }
        set { renderCache.auto = newValue }
    }

    /// The unit rendering now and its progress 0…1; nil when nothing renders.
    var renderProgress: (range: TimeRange, progress: Double)? { renderCache.current }

    /// Deletes this project's render files; everything is drawn live again.
    func deleteRenderFiles() { renderCache.deleteFiles() }

    /// Bytes this project's render files take, and every project's.
    var renderFilesBytes: Int64 { renderCache.bytes }
    var allRenderFilesBytes: Int64 { renderCache.totalBytes }

    /// The most render files may take on this device (all projects together, in bytes; default 5 GB). Past it,
    /// the files used longest ago are deleted, never the open project's current ones.
    var renderCacheLimit: Int64 {
        get { RenderCacheController.limitBytes }
        set { RenderCacheController.limitBytes = newValue }
    }
}
