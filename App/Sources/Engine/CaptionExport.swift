import EditorCore
import Foundation

/// Both subtitle files and soft tracks must omit individual disabled clips.
/// A hidden track can still be chosen explicitly for subtitles without burn-in.
enum CaptionExport {
    static func cues(in project: Project, options: SubtitleOptions) -> [SubtitleCue] {
        guard let window = options.range.resolve(in: project) else { return [] }
        return cues(in: project, trackID: options.trackID, window: window,
                    shift: options.offset - window.start, keepStyling: options.keepStyling,
                    speakerNames: options.speakerNames)
    }

    /// Embedded samples use timeline time. Resolve the range and the track
    /// before filtering so disabling the last cue cannot shorten the export or
    /// silently select an older captions track.
    static func cues(in project: Project, trackID: UUID?, window: TimeRange,
                     shift: Time = .zero, keepStyling: Bool = false, speakerNames: [Int: String] = [:]) -> [SubtitleCue] {
        guard let id = trackID ?? project.captionTracks.first?.id,
              let index = project.tracks.firstIndex(where: { $0.id == id }) else { return [] }
        var source = project
        if project.tracks[index].clips.contains(where: { !$0.isEnabled }) {
            source.tracks[index].clips.removeAll { !$0.isEnabled }
        }
        return source.subtitleCues(trackID: id, keepStyling: keepStyling, window: window,
                                   shift: shift, speakerNames: speakerNames)
    }
}
