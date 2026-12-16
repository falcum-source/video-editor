import AVFoundation
import EditorCore
import Foundation

extension MediaLibrary {
    /// An index alone cannot identify a microphone. The same URL can reopen
    /// with another stream order after an external file replacement.
    func reviewedAudio(_ item: MediaItem, streams: [Int]) -> Loaded? {
        guard let entry = entry(item.id),
              entry.asset.url.standardizedFileURL == url(item).standardizedFileURL,
              (try? SpeakerMicrophones.resolve(item, trackIDs: entry.streams.map { Int($0.trackID) },
                                               selection: nil, hasTranscript: true, saved: streams)) != nil
        else { return nil }
        return entry
    }
}
