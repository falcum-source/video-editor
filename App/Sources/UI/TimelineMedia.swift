import EditorCore
import UIKit

extension EditorModel {
    // NEEDS ENGINE: expose the project's WaveformCache after opening its media.
    var waveforms: WaveformCache? { nil }

    // NEEDS ENGINE: use thumbnails to return a small image on the main queue at the source time.
    func timelineThumbnail(for item: MediaItem, at time: Time, completion: @escaping (UIImage?) -> Void) {
        completion(nil)
    }

    // NEEDS ENGINE: seek the player to this frame without starting playback.
    func timelineSeek(to time: Time) {}
}
