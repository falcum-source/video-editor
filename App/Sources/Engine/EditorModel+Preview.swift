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
        }
    }

    /// Frames per second, average drawing time and dropped frames while playing, refreshed once a second. Observe
    /// `model.player` to be told when it changes.
    var playbackStats: PlaybackStats { player.stats }
}
