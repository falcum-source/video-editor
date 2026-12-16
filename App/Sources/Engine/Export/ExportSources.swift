import EditorCore
import Foundation

/// Use one source selection for the queue's file checks and the renderer’s track checks.
/// Both sides of a played transition can contribute outside their clip boundaries.
enum ExportSources {
    static func visit(_ project: Project, range: TimeRange, video: Bool, audio: Bool,
                      _ body: (MediaItem, Clip, Bool, Bool) throws -> Void) rethrows {
        let flat = project.flattenedProtectingAudio(audio && !project.nested.isEmpty ? project.censoredMediaIDs : [])
        let sound = ClipSoundIndex(flat.tracks)
        let media = Dictionary(project.media.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let partial = range.start > .zero || range.end < flat.duration
        for (index, track) in flat.tracks.enumerated() {
            let picture = video && track.kind == .video && !track.hidden
            // A send may still feed the mix when the track's main output is muted.
            let audible = audio && !flat.mixPaths(for: track).isEmpty
            guard picture || audible else { continue }
            // The compositor and audio mix extend both clips across the played window.
            // A still or short export on either side of a cut can depend on both files.
            var transitionClips = Set<UUID>()
            if partial {
                for transition in flat.playedTransitions(trackIndex: index) where transition.window.overlaps(range) {
                    transitionClips.insert(transition.outgoing.id)
                    transitionClips.insert(transition.incoming.id)
                }
            }
            for clip in track.clips where clip.isEnabled && (clip.range.overlaps(range) || transitionClips.contains(clip.id)) {
                guard let item = media[clip.mediaID], item.hasFile else { continue }
                let needsPicture = picture && (item.kind == .video || item.kind == .image)
                var needsSound = audible && !clip.muted && sound.playsOwnSound(clip, on: track.kind, item: item)
                    && (clip.volume > 0 || clip.keyframes.volume.contains { $0.value > 0 })
                // Pictures hold the edge frame. Sound past either end of its file is
                // silence, even when the picture is still needed for a transition.
                if needsSound, !clip.range.overlaps(range) {
                    let first = clip.timelineTime(atSource: clip.reversed ? item.duration : .zero)
                    let last = clip.timelineTime(atSource: clip.reversed ? .zero : item.duration)
                    needsSound = TimeRange(start: first, end: last).overlaps(range)
                }
                guard needsPicture || needsSound else { continue }
                try body(item, clip, needsPicture, needsSound)
            }
        }
    }
}
