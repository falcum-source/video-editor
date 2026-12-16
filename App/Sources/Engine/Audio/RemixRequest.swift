import EditorCore
import Foundation

/// The music and destination confirmed by the editor. Selection alone isn't
/// enough because a relink or stream change preserves both UUIDs.
struct RemixRequest: Sendable {
    enum Failure: Error {
        case changed, mixedEdits, memory

        var message: String {
            switch self {
            case .changed: return "The music, audio track or destination changed. Select the music and retry."
            case .mixedEdits: return "These pieces have different audio settings or word replacements. Ungroup them before remixing."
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
        for next in pieces.dropFirst() {
            guard next.audioStream == first.audioStream, next.volume == first.volume, next.muted == first.muted,
                  next.isEnabled == first.isEnabled, next.censors == first.censors,
                  next.audioEffects.count == first.audioEffects.count else { throw Failure.mixedEdits }
            for (original, effect) in zip(first.audioEffects, next.audioEffects) {
                var matching = effect
                matching.id = original.id
                guard matching == original else { throw Failure.mixedEdits }
            }
        }
    }

    func isCurrent(_ project: Project) -> Bool {
        guard let latest = try? RemixRequest(project, clipID: clipID, target: target, reference: stream) else { return false }
        return latest.source == source && latest.trackID == trackID && latest.pieces == pieces && latest.rate == rate
            && latest.range == range && latest.item.fileName == item.fileName && latest.item.duration == item.duration
            && latest.item.audioStreams == item.audioStreams && latest.knownBeats == knownBeats
    }

    /// Core creates the square Float similarity matrix *before* bounding
    /// its path table. At 120 BPM three hours need 1.86 GB for that matrix
    /// alone. Include same-phase candidates, six other jumps per beat and
    /// the maximum path table in the estimate. No file-length cutoff.
    static func planningBytes(beats: Int, beatsPerBar: Int, samples: Int) -> Double {
        let n = Double(beats), units = max(0, n - 1)
        let matrix = units * units * Double(MemoryLayout<Float>.stride)
        let candidates = n * (ceil(n / Double(max(1, beatsPerBar))) + 6) * 16
        let path = (12_000_000 + n) * Double(MemoryLayout<Int32>.stride)
        return matrix + candidates + path + Double(samples) * Double(MemoryLayout<Float>.stride)
    }

    func plan(_ signal: AnalysisSignal, settings: MusicRemixSettings, budget: Double,
              progress: (Double) -> Void, cancelled: () -> Bool) throws -> (MusicRemixPlan, BeatGrid) {
        guard !cancelled() else { throw MusicRemixError.cancelled }
        guard let grid = knownBeats ?? BeatDetector.analyze(signal), grid.beats.count >= 4,
              grid.confidence >= 0.05 || knownBeats != nil else { throw MusicRemixError.noBeat }
        guard !cancelled() else { throw MusicRemixError.cancelled }
        progress(0.5)
        let f = MusicRemixer.features(signal, grid: grid, trimSilence: settings.trimSilence)
        guard !cancelled() else { throw MusicRemixError.cancelled }
        if Self.planningBytes(beats: f.beats.count, beatsPerBar: f.beatsPerBar, samples: signal.samples.count) > budget {
            // Core returns an already fitting song before allocating either table.
            let gaps = zip(f.beats, f.beats.dropFirst()).map { ($1 - $0).seconds }.sorted()
            let beat = gaps.isEmpty ? 0 : max(0.05, gaps[gaps.count / 2])
            let tolerance = settings.toleranceBeats.isFinite ? min(0.5, max(0.25, settings.toleranceBeats)) : 0.5
            guard abs((f.songEnd - f.songStart - range.duration).seconds) <= beat * tolerance else { throw Failure.memory }
        }
        progress(0.65)
        let plan = try MusicRemixer.plan(features: f, target: range.duration, settings: settings,
                                         progress: { progress(0.65 + 0.35 * $0) }, isCancelled: cancelled)
        return (plan, grid)
    }
}
