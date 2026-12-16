import Foundation

/// What is on screen during a stretch of the timeline in which nothing starts or ends.
public struct RenderSegment: Hashable, Sendable {
    public struct Layer: Hashable, Sendable {
        /// The clip's video track, counted from the lowest.
        public var trackIndex: Int
        public var clip: Clip
        /// Set while this clip takes part in a transition. Both clips of a transition are listed, the outgoing one
        /// first; either may be shown past its own edge (its source time is then before its start or past its end:
        /// hold the file's edge frame where the file has no more).
        public var transition: LayerTransition? = nil
        /// An adjustment layer: it has no picture; its effects, colour and masks change what is drawn under it.
        public var isAdjustment: Bool = false
        /// For a compound clip: the layers of its content at this time (lowest first, empty where it has no
        /// picture), drawn together before the compound clip's own effects apply. nil for any other clip.
        public var nested: [Layer]? = nil

        public init(trackIndex: Int, clip: Clip, transition: LayerTransition? = nil) {
            self.trackIndex = trackIndex; self.clip = clip; self.transition = transition
        }
    }
    public struct LayerTransition: Hashable, Sendable {
        public enum Role: Hashable, Sendable { case outgoing, incoming }
        public var kind: TransitionKind
        public var role: Role
        /// The whole transition, which may cover several segments: progress at time t is (t − start) / duration.
        public var window: TimeRange
        /// How the change speeds up and slows down (`easedProgress`).
        public var easing: Easing = .linear

        public init(kind: TransitionKind, role: Role, window: TimeRange, easing: Easing = .linear) {
            self.kind = kind; self.role = role; self.window = window; self.easing = easing
        }

        public func progress(at time: Time) -> Double {
            guard window.duration > .zero else { return 1 }
            return min(max(Double((time - window.start).flicks) / Double(window.duration.flicks), 0), 1)
        }

        /// `progress` through the transition's easing, 0…1: what the compositor draws by.
        public func easedProgress(at time: Time) -> Double { TransitionKind.ease(progress(at: time), easing) }
    }
    public var range: TimeRange
    /// Lowest layer first. Empty in a gap (a black frame).
    public var layers: [Layer]
}

public enum RenderPlan {
    /// The timeline cut into stretches with the same clips on screen, covering it from zero to its end without holes.
    public static func videoSegments(_ whole: Project) -> [RenderSegment] {
        // Switched-off clips keep their time (the length stays) but show nothing.
        var project = whole
        for t in project.tracks.indices { project.tracks[t].clips.removeAll { !$0.isEnabled } }
        let tracks = project.videoTracks
        let videoIndices = project.tracks.indices.filter { project.tracks[$0].kind == .video }
        var transitions: [[PlayedTransition]] = []
        var cuts: Set<Time> = [.zero, whole.duration]
        for (t, track) in tracks.enumerated() {
            let played = track.hidden ? [] : project.playedTransitions(trackIndex: videoIndices[t])
            transitions.append(played)
            guard !track.hidden else { continue }
            for clip in track.clips { cuts.insert(clip.start); cuts.insert(clip.end) }
            for p in played { cuts.insert(max(.zero, p.window.start)); cuts.insert(p.window.end) }
        }
        let times = cuts.sorted().filter { $0 <= whole.duration }
        var cursors = [Int](repeating: 0, count: tracks.count)
        var tCursors = [Int](repeating: 0, count: tracks.count)
        var out: [RenderSegment] = []
        for i in times.indices.dropLast() {
            let range = TimeRange(start: times[i], end: times[i + 1])
            var layers: [RenderSegment.Layer] = []
            for (t, track) in tracks.enumerated() where !track.hidden {
                let played = transitions[t]
                while tCursors[t] < played.count, played[tCursors[t]].window.end <= range.start { tCursors[t] += 1 }
                if tCursors[t] < played.count, played[tCursors[t]].window.start <= range.start {
                    let p = played[tCursors[t]]
                    layers.append(.init(trackIndex: t, clip: p.outgoing,
                                        transition: .init(kind: p.kind, role: .outgoing, window: p.window, easing: p.easing)))
                    layers.append(.init(trackIndex: t, clip: p.incoming,
                                        transition: .init(kind: p.kind, role: .incoming, window: p.window, easing: p.easing)))
                    continue
                }
                while cursors[t] < track.clips.count, track.clips[cursors[t]].end <= range.start { cursors[t] += 1 }
                if cursors[t] < track.clips.count, track.clips[cursors[t]].start <= range.start {
                    layers.append(.init(trackIndex: t, clip: track.clips[cursors[t]]))
                }
            }
            // Two stretches with the same layers (two gaps, or the cut in the middle of a transition) are one.
            if let last = out.last, last.layers == layers {
                out[out.count - 1].range = TimeRange(start: last.range.start, end: range.end)
            } else {
                out.append(RenderSegment(range: range, layers: layers))
            }
        }
        return finishLayers(out, in: project)
    }
}
