import EditorCore
import Foundation

/// The music and destination confirmed by the editor. Selection alone isn't
/// enough because a relink or stream change preserves both UUIDs.
struct RemixRequest: Sendable {
    enum Failure: Error {
        case changed, unavailable, silent, mixedEdits, animated, transition, handles, protected, memory

        var message: String {
            switch self {
            case .changed: return "The music, audio track or destination changed. Select the music and retry."
            case .unavailable: return "The music recording changed or couldn't be read. Use Relink media in the project menu."
            case .silent: return "The selected sound track is silent. Choose a track with music or relink the recording."
            case .mixedEdits: return "These pieces have different audio settings or word replacements. Ungroup them before remixing."
            case .animated: return "Remix would erase clip keyframes. Export the automated mix as one file, then remix it."
            case .transition: return "Remove the transition into this music before remixing."
            case .handles: return "There isn't enough sound after a cut to crossfade. Keep another ending bar or choose No fade."
            case .protected: return "This recording has other word replacements. Export the censored mix as one file, then remix it."
            case .memory: return "This recording needs too much memory to remix here. Export a shorter song and remix that file."
            }
        }
    }

    let clipID: UUID
    let target: MusicRemixTarget
    let source: MusicRemixSource
    let range: TimeRange
    let item: MediaItem
    let stream: Int
    private let trackID: UUID
    private let pieces: [Clip]
    private let rate: FrameRate

    /// The existing media-wide beat grid belongs to the first stream.
    var knownBeats: BeatGrid? { stream == 0 ? item.beats : nil }

    init(_ project: Project, clipID: UUID, target: MusicRemixTarget, reference: Int? = nil) throws {
        self.clipID = clipID
        self.target = target
        source = try project.musicRemixSource(of: clipID)
        range = try project.musicRemixRange(of: clipID, target: target)
        rate = project.settings.frameRate
        let track = project.tracks[source.trackIndex]
        guard !track.locked else { throw EditError.trackLocked }
        trackID = track.id
        let ids = Set(source.clipIDs)
        pieces = track.clips.filter { ids.contains($0.id) }
        guard let first = pieces.first, let media = project.mediaItem(source.mediaID) else { throw Failure.changed }
        item = media
        stream = reference ?? first.audioStreamIndex
        guard first.audioStreams(of: media.audioStreamCount).contains(stream) else { throw Failure.changed }
        // Core builds every output piece from the first clip. Never silently
        // substitute that clip's mic, levels or censors for a different one.
        guard pieces.allSatisfy({ $0.keyframes.isEmpty }) else { throw Failure.animated }
        guard first.transitionIn == nil else { throw Failure.transition }
        for (previous, next) in zip(pieces, pieces.dropFirst()) {
            guard next.audioStream == first.audioStream, next.volume == first.volume, next.muted == first.muted,
                  next.isEnabled == first.isEnabled, next.censors == first.censors,
                  previous.fadeOut == .zero, next.fadeIn == .zero, next.name == first.name, next.label == first.label,
                  next.audioEffects.count == first.audioEffects.count else { throw Failure.mixedEdits }
            for (original, effect) in zip(first.audioEffects, next.audioEffects) {
                var matching = effect
                matching.id = original.id
                guard matching == original else { throw Failure.mixedEdits }
            }
        }
    }

    /// Planning starts from the whole song. A word removed on another
    /// piece of this recording must not reappear when we revisit that part.
    func protectsSpeech(in root: Project) -> Bool {
        guard let first = pieces.first else { return false }
        let aliases = Set(root.media.lazy.filter { $0.fileName == item.fileName }.map(\.id))
        let kept = first.censors ?? []
        func safe(_ tracks: [Track]) -> Bool {
            for track in tracks {
                for clip in track.clips where clip.censors != nil && aliases.contains(clip.mediaID) {
                    for edit in clip.censors ?? [] where first.playsAllAudioStreams || edit.stream == stream {
                        if !kept.contains(edit) { return false }
                    }
                }
            }
            return true
        }
        return safe(root.tracks) && root.nested.allSatisfy { safe($0.tracks) }
    }

    func isCurrent(_ project: Project) -> Bool {
        guard let latest = try? RemixRequest(project, clipID: clipID, target: target, reference: stream) else { return false }
        return latest.source == source && latest.trackID == trackID && latest.pieces == pieces && latest.rate == rate
            && latest.range == range && latest.item.fileName == item.fileName && latest.item.duration == item.duration
            && latest.item.audioStreams == item.audioStreams && latest.knownBeats == knownBeats
    }

    /// Finish inside the same undo step. The last piece can lose a frame
    /// at EOF, even after rounding the join to a frame.
    func finishPlacement(_ plan: MusicRemixPlan, pieces ids: [UUID], in project: inout Project,
                         settings: MusicRemixSettings) throws -> (plan: MusicRemixPlan, shorterFade: Bool) {
        guard let track = project.tracks.first(where: { $0.id == trackID }) else { throw Failure.changed }
        let wanted = Set(ids)
        let clips = track.clips.filter { wanted.contains($0.id) }
        guard let first = clips.first, let last = clips.last, first.start == range.start,
              clips.map(\.id) == ids, clips.allSatisfy({ $0.mediaID == item.id }),
              zip(clips, clips.dropFirst()).allSatisfy({ $0.end == $1.start }) else { throw Failure.changed }
        var result = plan
        result.mediaID = item.id
        result.duration = last.end - first.start
        result.segments = clips.map { MusicRemixSegment(sourceStart: $0.sourceStart, sourceEnd: $0.sourceRange.end) }
        // Core can skip a sub-frame intro. Match each retained jump by its
        // exact landing beat, keeping its similarity and bar information.
        var remaining = plan.jumps[...]
        result.jumps = []
        var shorterFade = false
        for (outgoing, incoming) in zip(clips, clips.dropFirst()) {
            guard let index = remaining.firstIndex(where: { $0.to == incoming.sourceStart }) else { throw Failure.changed }
            var jump = remaining[index]
            jump.from = outgoing.sourceRange.end
            result.jumps.append(jump)
            remaining = remaining[(index + 1)...]
            // A loop may restart at the very first sample. Playing a
            // centred fade there would jump from silence to half volume.
            // playedTransitions puts an odd frame on the outgoing tail.
            if var fade = incoming.transitionIn {
                let head = rate.floor(max(.zero, incoming.sourceStart - plan.songRange.start))
                let tail = rate.floor(max(.zero, min(item.duration, plan.songRange.end) - outgoing.sourceRange.end))
                let safe = min(fade.duration, head + head + rate.frame, tail + tail)
                guard safe >= rate.frame else { throw Failure.handles }
                if safe < fade.duration {
                    fade.duration = safe
                    try project.setTransition(incoming.id, fade)
                    shorterFade = true
                }
            }
        }
        result.withinTolerance = abs(result.error.seconds) <= Self.tolerance(settings) * plan.beat.seconds + 1e-6
        return (result, shorterFade)
    }

    private static func tolerance(_ settings: MusicRemixSettings) -> Double {
        settings.toleranceBeats.isFinite ? min(8, max(0.25, settings.toleranceBeats)) : 1
    }

    /// Core creates the square Float similarity matrix *before* bounding
    /// its path table. At 120 BPM three hours need 1.86 GB for that matrix
    /// alone. Include same-phase candidates, six other jumps per beat and
    /// the maximum path table in the estimate. No file-length cutoff.
    static func planningBytes(beats: Int, beatsPerBar: Int, samples: Int) -> Double {
        let n = Double(beats), units = max(0, n - 1)
        let matrix = units * units * Double(MemoryLayout<Float>.stride)
        let candidates = n * (ceil(n / Double(max(1, beatsPerBar))) + 6) * 16
        let path = (pathLimit + n) * Double(MemoryLayout<Int32>.stride)
        return matrix + candidates + path + Double(samples) * Double(MemoryLayout<Float>.stride)
    }

    private static let pathLimit = 12_000_000.0  // MusicRemixer.plan

    /// Avoid analysing every spectrum and beat pair for a job guaranteed
    /// to exceed the budget. The common case needs no second silence scan.
    private func checkSize(_ signal: AnalysisSignal, grid: BeatGrid,
                           settings: MusicRemixSettings, budget: Double) throws {
        func estimate(_ count: Int) -> Double {
            Self.planningBytes(beats: count, beatsPerBar: grid.beatsPerBar, samples: signal.samples.count)
        }
        guard estimate(grid.beats.count) > budget ||
                range.duration.seconds / 0.05 * Double(grid.beats.count) > Self.pathLimit else { return }
        let song = MusicRemixer.songRange(signal, trim: settings.trimSilence)
        var beats: [Time] = []
        for beat in grid.beats where beat >= song.start && beat <= song.end {
            if let last = beats.last, beat <= last { continue }
            beats.append(beat)
        }
        guard beats.count >= 2, let first = beats.first, let last = beats.last else { throw MusicRemixError.tooShort }
        let gaps = zip(beats, beats.dropFirst()).map { ($1 - $0).seconds }.sorted()
        let period = max(0.05, gaps[gaps.count / 2])
        // Core returns an already fitting song before allocating either table.
        let fits = min(period / 2, period * Self.tolerance(settings) + 1e-6)
        guard abs((song.duration - range.duration).seconds) > fits else { return }
        guard estimate(beats.count) <= budget else { throw Failure.memory }
        // The shortest beat cannot exceed the median. Both path search
        // bounds therefore need at least this many rows, excluding tails.
        let body = range.duration - (first - song.start) - (song.end - last)
        let rows = floor(body.seconds / period)
        if rows * Double(beats.count) > Self.pathLimit { throw MusicRemixError.tooLong }
    }

    func plan(_ signal: AnalysisSignal, settings: MusicRemixSettings, budget: Double,
              progress: (Double) -> Void, cancelled: () -> Bool) throws -> (MusicRemixPlan, BeatGrid) {
        guard !cancelled() else { throw MusicRemixError.cancelled }
        // A saved grid bypasses detection. It can't make a silent recording usable.
        guard signal.samples.contains(where: { $0.isFinite && $0 != 0 }) else { throw Failure.silent }
        guard let grid = knownBeats ?? BeatDetector.analyze(signal), grid.beats.count >= 4,
              grid.confidence >= 0.05 || knownBeats != nil else { throw MusicRemixError.noBeat }
        guard !cancelled() else { throw MusicRemixError.cancelled }
        progress(0.5)
        guard !cancelled() else { throw MusicRemixError.cancelled }
        try checkSize(signal, grid: grid, settings: settings, budget: budget)
        guard !cancelled() else { throw MusicRemixError.cancelled }
        let f = MusicRemixer.features(signal, grid: grid, trimSilence: settings.trimSilence)
        guard !cancelled() else { throw MusicRemixError.cancelled }
        progress(0.65)
        let plan = try MusicRemixer.plan(features: f, target: range.duration, settings: settings,
                                         progress: { progress(0.65 + 0.35 * $0) }, isCancelled: cancelled)
        return (plan, grid)
    }
}
