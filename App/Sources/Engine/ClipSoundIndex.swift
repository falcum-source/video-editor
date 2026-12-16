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
        guard track == .video, let link = clip.linkID else { return true }
        return !partners.contains(Partner(link: link, media: clip.mediaID))
    }
}
