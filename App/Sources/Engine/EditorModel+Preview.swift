import EditorCore
import Foundation

// How the preview draws and how smoothly it plays. Device settings: not part of the project.
extension EditorModel {
    /// How large the preview draws its frames (`PreviewQuality`). Remembered on this device for every project;
    /// export always draws at the project's size.
    var previewQuality: PreviewQuality {
        get { player.previewQuality }
        set {
            guard newValue != player.previewQuality else { return }
            objectWillChange.send()
            player.previewQuality = newValue
            PreviewQuality.saved = newValue
            performance.qualityChanged()
        }
    }

    /// Frames per second, average drawing time and dropped frames while playing, refreshed once a second. Observe
    /// `model.performance` (not the player: it doesn't announce these) to be told when it changes.
    var playbackStats: PlaybackStats { performance.stats }

    /// What the Automatic preview quality is doing and why (its level and size, heat, Low Power Mode, background
    /// work paused), for a small indicator; `performanceState.summary` is a ready line of text, nil when there is
    /// nothing to say. Observe `model.performance` to be told when it changes.
    var performanceState: PerformanceState { performance.state }
}
