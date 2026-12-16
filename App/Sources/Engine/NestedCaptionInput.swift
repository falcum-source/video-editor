import EditorCore
import Foundation

/// Opt-in, read-only view for caption placement. Derived clips have no
/// editable ID in the parent project. Never pass them to transcript edits,
/// speaker training, source selection or the project history.
enum NestedCaptionInput {
    enum Issue: LocalizedError {
        case changed, mixed, edited, silent, trim
        var errorDescription: String? {
            let reason: String
            switch self {
            case .changed: reason = "The saved words, reviewed speakers or original microphone couldn’t be verified."
            case .mixed: reason = "Nested transcript needs one audible recording with no overlapping clips."
            case .edited: reason = "This edit has titles, masking or timing and sound changes that need a fresh listen."
            case .silent: reason = "No audible nested words were found."
            case .trim: reason = "A trim cuts through a saved word."
            }
            return reason + " Choose Timeline audio to listen to this edit."
        }
    }

    static func offered(in project: Project) -> Bool {
        guard !project.nested.isEmpty else { return false }
        let ids = Set(project.nested.map(\.id))
        return project.tracks.contains { $0.clips.contains { ids.contains($0.mediaID) } }
    }

    static func timeline(_ project: Project, files: [UUID: Transcript], routes: [UUID: [Int]]) throws -> Project {
        guard offered(in: project), project.mix == MixRouting(), project.masterVolume > 0 else { throw Issue.edited }
        let sequences = Set(project.nested.map(\.id))
        let direct = project.transcribedClips()
        guard direct.allSatisfy({ sequences.contains($0.clip.mediaID) }) else { throw Issue.mixed }

        // A muted camera may no longer own the sound, but its replacement
        // captions or tracked mask can still be protecting the original.
        var pending = [project.tracks]
        var visited = Set<UUID>()
        while let tracks = pending.popLast() {
            for track in tracks {
                try Task.checkCancellation()
                for clip in track.clips {
                    if clip.title != nil || clip.censors?.isEmpty == false || !clip.masks.isEmpty ||
                        !clip.keyframes.volume.isEmpty || !clip.audioEffects.isEmpty ||
                        clip.transitionIn != nil || clip.fadeIn > .zero || clip.fadeOut > .zero {
                        throw Issue.edited
                    }
                    guard sequences.contains(clip.mediaID) else { continue }
                    // Compounds play ramps at their average speed and don't
                    // reverse the inner media. Never assume the ideal clock.
                    if clip.isRemapped { throw Issue.edited }
                    if visited.insert(clip.mediaID).inserted, let inner = project.sequenceTracks(clip.mediaID) {
                        pending.append(inner)
                    }
                }
            }
        }

        let flat = CaptionInputs.speechMix(project).flattenedForPlayback()
        let active = Set(flat.tracks.lazy.filter { !flat.mixPaths(for: $0).isEmpty }.map(\.id))
        var parts: [Clip] = []
        var media: MediaItem?
        for (clip, track) in flat.transcribedClips() where active.contains(track) && clip.volume > 0 {
            guard !sequences.contains(clip.mediaID) else { continue }
            if media == nil { media = project.mediaItem(clip.mediaID) }
            guard let media, clip.mediaID == media.id else { throw Issue.mixed }
            guard let route = routes[media.id], !route.isEmpty,
                  Set(route).isSubset(of: clip.audioStreams(of: media.audioStreamCount)) else { throw Issue.changed }
            guard !clip.reversed, clip.start >= .zero, clip.end <= project.duration else { throw Issue.edited }
            parts.append(clip)
        }
        guard let media, !parts.isEmpty else { throw Issue.silent }
        guard let file = files[media.id], file.mediaID == media.id,
              file.words.contains(where: { (0..<64).contains($0.speaker ?? -1) && $0.speakerCleared != true }) else { throw Issue.changed }
        parts.sort { $0.start < $1.start }
        guard zip(parts, parts.dropFirst()).allSatisfy({ $0.end <= $1.start }) else { throw Issue.mixed }
        // A split host gets new track IDs per piece. Put its non-overlapping
        // sound on one lane, so contiguous cuts are joined before applying the
        // usual word timing rules. Keep true jumps and repetitions separate.
        var view = project
        view.tracks = [Track(kind: .audio, name: "", clips: parts)]
        // Core keeps words that are at least half inside a clip. For
        // cross-sequence reuse, don't recover an entire word from a
        // fragment. Test every exposed edge, including overlapping voices.
        let passages = CaptionTranscript.passages(in: view)
        var edges = passages.flatMap { [$0.first.sourceRange.start, $0.last.sourceRange.end] }.sorted(by: >)
        var previous = Time.zero
        for (i, word) in file.words.enumerated() {
            if i.isMultiple(of: 512) { try Task.checkCancellation() }
            guard word.start >= previous, word.duration >= .zero else { throw Issue.changed }
            previous = word.start
            while let boundary = edges.last, boundary <= word.start { edges.removeLast() }
            if let boundary = edges.last, boundary < word.end { throw Issue.trim }
        }
        return view
    }
}
