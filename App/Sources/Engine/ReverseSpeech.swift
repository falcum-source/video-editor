import EditorCore
import Foundation

/// A Reverse edit stores a finished PCM replacement. Its direction at
/// creation isn't recorded. Neither the current clip direction nor the
/// fact it was censored proves that the word is unintelligible.
enum ReverseSpeech {
    static let notice = "A saved Reverse edit can play a word forwards. Use Mute or Bleep in Auto censor to hide it."

    static func embedded(in board: ClipClipboard) -> Bool {
        board.lanes.contains { $0.clips.contains(where: stored) }
            || board.nested.contains { $0.tracks.contains { $0.clips.contains(where: stored) } }
    }

    private static func stored(_ clip: Clip) -> Bool {
        clip.censors?.contains { $0.sound == .reverse && $0.replacement?.isEmpty == false } == true
    }

    /// Only when opening a project or starting an export. Use the same
    /// linked sound, sends, nested clips and range as the exporter.
    static func first(in project: Project, range: ExportRange = .whole, audio: Bool = true) -> Time? {
        guard audio, project.tracks.contains(where: { $0.clips.contains(where: stored) })
                || project.nested.contains(where: { $0.tracks.contains { $0.clips.contains(where: stored) } }),
              let span = range.resolve(in: project) else { return nil }
        let flat = project.flattenedForPlayback()
        let sound = ClipSoundIndex(flat.tracks)
        let media = Dictionary(project.media.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var earliest: Time?
        for (index, track) in flat.tracks.enumerated() where track.clips.contains(where: stored) {
            let paths = flat.mixPaths(for: track)
            guard !paths.isEmpty else { continue }
            let played = flat.playedTransitions(trackIndex: index)
            let incoming = Dictionary(played.map { ($0.incoming.id, $0) }, uniquingKeysWith: { a, _ in a })
            let outgoing = Dictionary(played.map { ($0.outgoing.id, $0) }, uniquingKeysWith: { a, _ in a })
            for clip in track.clips where clip.isEnabled && !clip.muted {
                let into = incoming[clip.id], out = outgoing[clip.id]
                guard clip.censors != nil || into?.outgoing.censors != nil || out?.incoming.censors != nil,
                      let item = media[clip.mediaID], sound.playsOwnSound(clip, on: track.kind, item: item),
                      clip.volume > 0 || clip.keyframes.volume.contains(where: { $0.value > 0 }) else { continue }
                let streams = clip.audioStreams(of: item.audioStreamCount)
                let body = TimeRange(start: into?.window.start ?? clip.start, end: out?.window.end ?? clip.end)
                lazy var ramp = AudioRampMap(clip, before: clip.start - body.start, after: body.end - clip.end,
                                             mediaLength: item.duration, hold: PictureHold(),
                                             step: Time(flicks: flat.settings.frameRate.frame.flicks * TimeRemapRenderer.stepFrames))
                // Include possible delay/reverb tails entering a partial export.
                let tails = paths.contains(where: \.hasEffects) || clip.audioEffects.contains(where: \.enabled)
                func inspect(_ source: Clip, within window: TimeRange) {
                    guard clip.mediaID == source.mediaID else { return }
                    for edit in source.censors ?? [] where edit.sound == .reverse && edit.level > 0 {
                        guard streams.contains(edit.stream), edit.replacement?.isEmpty == false else { continue }
                        let a = ramp?.timelineTime(atSource: edit.source.start) ?? clip.timelineTime(atSource: edit.source.start)
                        let b = ramp?.timelineTime(atSource: edit.source.end) ?? clip.timelineTime(atSource: edit.source.end)
                        let start = max(window.start, min(a, b)), end = min(window.end, max(a, b))
                        guard start < end, start < span.end, tails || end > span.start else { continue }
                        earliest = min(earliest ?? start, start)
                    }
                }
                inspect(clip, within: body)
                if let into { inspect(into.outgoing, within: TimeRange(start: body.start, end: clip.start)) }
                if let out { inspect(out.incoming, within: TimeRange(start: clip.end, end: body.end)) }
            }
        }
        return earliest
    }
}
