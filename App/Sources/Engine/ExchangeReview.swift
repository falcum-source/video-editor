import EditorCore
import Foundation

/// Editable files describe cuts. They do not apply the renderer's privacy
/// effects to source media. Review the same snapshot that is being written.
struct ExchangeReview {
    private struct Link: Hashable {
        let group: UUID
        let media: UUID
    }

    private(set) var omittedDisabled = false
    private(set) var omittedMutedOrHidden = false
    private(set) var hasPrivateEdits = false
    private(set) var hasHiddenContent = false
    private var sourceMayRestoreAudio = false
    private var multipleMics = false
    private var multicam = false

    /// Keep all lanes, so omitting a clip cannot promote another lane in an
    /// EDL or change a multicam angle. XML supports disabled lanes, but the
    /// writers currently emit clips with Enable off as ordinary active clips.
    mutating func prepare(_ project: inout Project, format: ExchangeFormat) {
        let streams = Dictionary(project.media.lazy.map { ($0.id, $0.audioStreamCount) },
                                 uniquingKeysWith: { first, _ in first })
        let cameras = Set(project.nested.compactMap { $0.multicam != nil ? $0.id : nil })
        if !cameras.isEmpty {
            multicam = (project.tracks + project.nested.flatMap(\.tracks)).contains { track in
                track.clips.contains { $0.isEnabled && cameras.contains($0.mediaID) }
            }
        }
        prepare(&project.tracks, format: format, streams: streams)
        for i in project.nested.indices {
            prepare(&project.nested[i].tracks, format: format, streams: streams)
        }
    }

    private mutating func prepare(_ tracks: inout [Track], format: ExchangeFormat, streams: [UUID: Int]) {
        var removedSounds = Set<Link>()
        var retainedSounds = Set<Link>()
        for track in tracks where track.kind == .audio {
            for clip in track.clips {
                guard let group = clip.linkID else { continue }
                let link = Link(group: group, media: clip.mediaID)
                if !clip.isEnabled || (format == .edl && (track.muted || clip.muted)) {
                    removedSounds.insert(link)
                } else {
                    retainedSounds.insert(link)
                }
            }
        }
        removedSounds.subtract(retainedSounds)
        for i in tracks.indices {
            let track = tracks[i]
            var changed = false
            var kept: [Clip] = []
            for var clip in track.clips {
                if clip.censors?.isEmpty == false || !clip.masks.isEmpty { hasPrivateEdits = true }
                guard clip.isEnabled else {
                    omittedDisabled = true
                    changed = true
                    continue
                }
                let inactive = track.kind == .video ? track.hidden : track.muted || clip.muted
                if inactive {
                    // EDL has no inactive state and would play these clips.
                    if format == .edl {
                        omittedMutedOrHidden = true
                        changed = true
                        continue
                    }
                    hasHiddenContent = true
                }
                let count = streams[clip.mediaID] ?? 0
                if count > 1 { multipleMics = true }
                if count > 1 || (count > 0 && (track.muted || clip.muted)) {
                    sourceMayRestoreAudio = true
                }
                if track.kind == .video, !clip.muted {
                    // Removing the last linked sound strip would cause the
                    // writer to synthesize a fresh copy from the picture.
                    let lostSound = clip.linkID.map { removedSounds.contains(Link(group: $0, media: clip.mediaID)) } ?? false
                    if lostSound || track.muted {
                        clip.muted = true
                        changed = true
                    }
                }
                kept.append(clip)
            }
            if changed { tracks[i].clips = kept }
        }
    }

    var notes: [String] {
        var result: [String] = []
        if omittedDisabled { result.append("Disabled clips were omitted to keep them from playing in the other editor.") }
        if omittedMutedOrHidden { result.append("EDL omits hidden picture and muted audio clips.") }
        return result
    }

    func disclosure(media: ArchiveMediaMode, referencesFiles: Bool) -> String? {
        var lines: [String] = []
        if multipleMics {
            lines.append("Microphone choices and mixes may change. Check each source track in the other editor.")
        }
        if multicam {
            lines.append("Multicam switching won’t transfer. Check the picture and audio for each angle.")
        }
        if hasPrivateEdits {
            lines.append("Bleeps, word mutes and masks don’t transfer. Share a rendered video to keep those edits.")
        }
        if hasHiddenContent { lines.append("Hidden text and muted clips can be recovered.") }
        if referencesFiles {
            switch media {
            case .all:
                lines.append("This ZIP includes whole source files with original audio and video.")
            case .trimmed:
                lines.append("Trimmed files can include unused sections, every microphone and even whole originals.")
            case .none:
                if hasPrivateEdits || hasHiddenContent || sourceMayRestoreAudio || omittedDisabled || omittedMutedOrHidden {
                    lines.append("Relinking can restore the original audio and video.")
                }
            }
        }
        return lines.isEmpty ? nil : lines.joined(separator: " ")
    }
}
