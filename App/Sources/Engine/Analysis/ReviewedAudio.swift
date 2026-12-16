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

extension Project {
    /// A microphone moved to another index could come through an uncensored
    /// sibling strip. Protect every strip of that recording, even across nests.
    var censoredMediaIDs: Set<UUID> {
        var ids = Set<UUID>()
        func collect(_ timeline: [Track]) {
            for track in timeline {
                for clip in track.clips where clip.censors?.isEmpty == false {
                    ids.insert(clip.mediaID)
                }
            }
        }
        collect(tracks)
        for sequence in nested { collect(sequence.tracks) }
        return ids
    }
}

extension MediaLibrary.Loaded {
    /// Proxies keep the original sound tracks. Compare those tracks, not the
    /// proxy video URL or the IDs of separately generated reverse audio files.
    func matchesCensorTracks(of item: MediaItem) -> Bool {
        item.matchesAudioTrackIDs(streams.lazy.map { Int($0.trackID) })
    }
}

extension MediaItem {
    /// Older projects can have no stream list or unknown (zero) track IDs.
    func matchesAudioTrackIDs<IDs: Collection>(_ actual: IDs) -> Bool where IDs.Element == Int, IDs.Index == Int {
        guard let saved = audioStreams, !saved.isEmpty else { return true }
        guard actual.count == saved.count else { return false }
        return saved.allSatisfy { stream in
            actual.indices.contains(stream.index)
                && (stream.trackID == 0 || stream.trackID == actual[stream.index])
        }
    }
}
