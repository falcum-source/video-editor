import EditorCore
import Foundation

/// A ripple edit needs the streams actually heard at each cut. Read a
/// microphone once, apply its peaks to every use (including mixed clips),
/// then release the waveform before asking for another long recording.
actor SilenceInput {
    struct Route: Hashable, Sendable {
        let mediaID: UUID
        let stream: Int
    }

    private struct Use {
        let clip: Clip
        let transitions: [TimeRange]
        let length: Time
    }

    nonisolated let routes: [Route]
    private var pending: [Route: [Use]]
    private var levels: [Double]
    private let settings: SilenceSettings
    private let scope: TimeRange
    private let rate: FrameRate

    init(_ project: Project, settings: SilenceSettings, tracks: [UUID]? = nil, within: TimeRange? = nil,
         streamCount: (MediaItem) -> Int = { $0.audioStreamCount }) throws {
        var listening = project
        if let tracks {
            // Keep the partners, solo state and bus routing intact while
            // expanding only the sound of the requested host tracks.
            for t in listening.tracks.indices where !tracks.contains(listening.tracks[t].id) {
                listening.tracks[t].muted = true
            }
        }
        let flat = listening.flattenedForPlayback()
        let sound = ClipSoundIndex(flat.tracks)
        let items = Dictionary(flat.media.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let rate = project.settings.frameRate
        let scope = TimeRange(start: max(.zero, rate.ceil(within?.start ?? .zero)),
                              end: min(project.duration, rate.floor(within?.end ?? project.duration)))
        var counts: [UUID: Int] = [:]
        var pending: [Route: [Use]] = [:]
        for (t, track) in flat.tracks.enumerated() where !flat.mixPaths(for: track).isEmpty {
            var windows: [UUID: [TimeRange]] = [:]
            for transition in flat.playedTransitions(trackIndex: t) {
                windows[transition.outgoing.id, default: []].append(transition.window)
                windows[transition.incoming.id, default: []].append(transition.window)
            }
            for clip in track.clips where clip.isEnabled && !clip.muted && !clip.freeze {
                let windows = windows[clip.id] ?? []
                guard clip.range.overlaps(scope) || windows.contains(where: { $0.overlaps(scope) }) else { continue }
                guard let item = items[clip.mediaID] else { throw EditError.noSound }
                guard item.kind != .sequence, sound.playsOwnSound(clip, on: track.kind, item: item),
                      clip.volume > 0 || clip.keyframes.volume.contains(where: { $0.value > 0 }) else { continue }
                let count = counts[item.id] ?? streamCount(item)
                counts[item.id] = count
                let streams = clip.audioStreams(of: count)
                guard !streams.isEmpty else { throw EditError.noSound }
                for stream in streams {
                    let route = Route(mediaID: item.id, stream: stream)
                    pending[route, default: []].append(Use(clip: clip, transitions: windows, length: item.duration))
                }
            }
        }
        self.scope = scope
        self.rate = rate
        self.settings = settings.clamped
        self.pending = pending
        routes = Array(pending.keys)
        let step = settings.clamped.step.flicks
        let count = (project.duration.flicks + step - 1) / step
        levels = Array(repeating: -.infinity, count: pending.isEmpty ? 0 : Int(count))
    }

    func include(_ waveform: Waveform, for route: Route, cancelled: @Sendable () -> Bool = { false }) throws {
        guard let uses = pending[route], !waveform.isEmpty else { throw EditError.noSound }
        let step = settings.step
        for use in uses {
            let clip = use.clip
            var clock = PlaybackSourceClock(clip, rate: rate, transitions: use.transitions, mediaLength: use.length)
            let first = max(0, Int(clock.window.start.flicks / step.flicks))
            let end = min(levels.count, Int((clock.window.end.flicks + step.flicks - 1) / step.flicks))
            guard first < end else { continue }
            var time = max(clock.window.start, Time(flicks: Int64(first) * step.flicks))
            var from = clock.sourceTime(at: time)
            for i in first..<end {
                if i % 256 == 0, Task.isCancelled || cancelled() { throw CancellationError() }
                let next = min(clock.window.end, Time(flicks: Int64(i + 1) * step.flicks))
                let to = clock.sourceTime(at: next)
                // Include both neighbors in a bin straddling a cut. Source
                // time decreases on a reverse and can cross multiple ramp pieces.
                let range = TimeRange(start: min(from, to), end: max(from, to))
                if range.end > .zero {
                    let peak = Double(waveform.peak(in: range)) * max(0, clip.volume(at: time))
                    if peak > 0 { levels[i] = max(levels[i], 20 * log10(peak)) }
                }
                time = next
                from = to
            }
        }
        pending[route] = nil
    }

    func pauses() throws -> [TimeRange] {
        guard !routes.isEmpty, pending.isEmpty else { throw EditError.noSound }
        let pauses = SilenceDetector.silences(levels: levels, start: .zero, step: settings.step,
                                              settings: settings, frameRate: rate)
        return pauses.compactMap {
            let a = max(scope.start, $0.start), b = min(scope.end, $0.end)
            return b - a >= rate.frame ? TimeRange(start: a, end: b) : nil
        }
    }
}
