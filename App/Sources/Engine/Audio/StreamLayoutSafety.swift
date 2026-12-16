import EditorCore
import Foundation

/// A merged clip has just one mute control. Never let it override a
/// silent microphone, or double a strip detached by an earlier J/L cut.
enum StreamLayoutSafety: Error {
    case duplicate, incompatible, silentDestination

    var message: String {
        switch self {
        case .duplicate: return "A separate clip already plays this track in sync. Keep the clips separate or undo the split edit first."
        case .incompatible: return "These sound clips have different mute or routing states. Check mute, solo and levels before changing the layout."
        case .silentDestination: return "A destination track is silent. Check mute, solo and routing before separating."
        }
    }

    static func check(_ clips: [Clip], targets: [UUID], from original: Project, in result: inout Project) throws {
        guard let base = clips.first, let source = original.locate(base.id) else { throw EditError.noSound }
        let sourceSilent = original.mixPaths(for: original.tracks[source.track]).isEmpty
        if targets.count == 1, clips.count > 1 {
            func silent(_ c: Clip) -> Bool {
                c.muted || !c.isEnabled || (c.keyframes.volume.isEmpty ? c.volume <= 0 : !c.keyframes.volume.contains { $0.value > 0 })
            }
            for sibling in clips.dropFirst() {
                guard let at = original.locate(sibling.id), silent(sibling) == silent(base),
                      original.mixPaths(for: original.tracks[at.track]).isEmpty == sourceSilent else {
                    throw Self.incompatible
                }
            }
        }
        let prior = Set(clips.flatMap { original.audioStreams(of: $0) })
        let exclude = Set(targets)
        for id in targets {
            guard let at = result.locate(id) else { throw EditError.noSuchClip }
            let track = result.tracks[at.track]
            let target = track.clips[at.clip]
            // Core gives new clips their own mute switch, initially off.
            if !clips.contains(where: { $0.id == id }) {
                if base.muted {
                    result.tracks[at.track].clips[at.clip].muted = true
                } else if base.isEnabled, result.mixPaths(for: track).isEmpty != sourceSilent {
                    throw sourceSilent ? Self.incompatible : Self.silentDestination
                }
            }
            let added = Set(result.audioStreams(of: target)).subtracting(prior)
            guard !added.isEmpty else { continue }
            for row in result.tracks {
                for other in row.clips where other.mediaID == base.mediaID && !exclude.contains(other.id)
                    && other.range.overlaps(base.range) && (row.kind == .audio || !other.muted)
                    && result.playsOwnSound(other) && !added.isDisjoint(with: result.audioStreams(of: other)) {
                    let start = max(base.start, other.start), end = min(base.end, other.end)
                    if base.sourceTime(at: start) == other.sourceTime(at: start),
                       base.sourceTime(at: end) == other.sourceTime(at: end) { throw Self.duplicate }
                }
            }
        }
    }
}
