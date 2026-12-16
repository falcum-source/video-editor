import EditorCore
import Foundation

/// Project.playsOwnSound for a pass that already has the clip's track and media item.
/// A split recording can have many sound clips, all with the same link and source.
/// Keep the lookup local to the tracks being drawn or composed, including flattened tracks.
struct ClipSoundIndex {
    private struct Partner: Hashable {
        let link: UUID
        let media: UUID
    }

    private let partners: Set<Partner>

    init(_ tracks: [Track]) {
        var audio: Set<Partner> = []
        for track in tracks where track.kind == .audio {
            for clip in track.clips {
                if let link = clip.linkID { audio.insert(Partner(link: link, media: clip.mediaID)) }
            }
        }
        partners = audio
    }

    func playsOwnSound(_ clip: Clip, on track: TrackKind, item: MediaItem?) -> Bool {
        guard !clip.freeze, let item, item.id == clip.mediaID,
              item.kind == .audio || (item.hasAudio && (item.kind == .video || item.kind == .sequence)) else {
            return false
        }
        // A muted or disabled sound partner must still suppress the picture's copy.
        return track != .video || !hasSoundPartner(clip)
    }

    fileprivate func hasSoundPartner(_ clip: Clip) -> Bool {
        guard let link = clip.linkID else { return false }
        return partners.contains(Partner(link: link, media: clip.mediaID))
    }
}

extension Project {
    /// A compound can expand its picture and sound via separate hosts.
    /// A picture that loses its sound partner during expansion would play
    /// raw audio alongside (or instead of) a bleep on the other host.
    /// Resolve those links inside their original sequences, before host
    /// trimming, muting or camera selection. Never change the stored edit.
    func flattenedProtectingAudio(_ protected: Set<UUID>) -> Project {
        guard !protected.isEmpty, !nested.isEmpty else { return flattenedForPlayback() }
        // A second nest can lose the intermediate sound host too, so
        // carry protection up through every containing sequence.
        let candidates = protected.union(nested.lazy.map(\.id))
        var parents: [UUID: Set<UUID>] = [:]
        for sequence in nested {
            for track in sequence.tracks {
                for clip in track.clips where candidates.contains(clip.mediaID) {
                    parents[clip.mediaID, default: []].insert(sequence.id)
                }
            }
        }
        var covered = protected, todo = Array(protected)
        while let current = todo.popLast() {
            for parent in parents[current] ?? [] where covered.insert(parent).inserted {
                todo.append(parent)
            }
        }
        var playback = self
        for i in nested.indices {
            let tracks = nested[i].tracks
            let owners = ClipSoundIndex(tracks)
            for t in tracks.indices where tracks[t].kind == .video {
                for c in tracks[t].clips.indices {
                    let clip = tracks[t].clips[c]
                    guard !clip.muted, covered.contains(clip.mediaID), owners.hasSoundPartner(clip) else { continue }
                    playback.nested[i].tracks[t].clips[c].muted = true
                }
            }
        }
        return playback.flattenedForPlayback()
    }
}
