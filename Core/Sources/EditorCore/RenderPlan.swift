import Foundation

/// What is on screen during a stretch of the timeline in which nothing starts or ends.
public struct RenderSegment: Hashable, Sendable {
    public struct Layer: Hashable, Sendable {
        /// The clip's video track, counted from the lowest.
        public var trackIndex: Int
        public var clip: Clip
    }
    public var range: TimeRange
    /// Lowest layer first. Empty in a gap (a black frame).
    public var layers: [Layer]
}

public enum RenderPlan {
    /// The timeline cut into stretches with the same clips on screen, covering it from zero to its end without holes.
    public static func videoSegments(_ project: Project) -> [RenderSegment] {
        let tracks = project.videoTracks
        var cuts: Set<Time> = [.zero, project.duration]
        for track in tracks where !track.hidden {
            for clip in track.clips { cuts.insert(clip.start); cuts.insert(clip.end) }
        }
        let times = cuts.sorted()
        var cursors = [Int](repeating: 0, count: tracks.count)
        var out: [RenderSegment] = []
        for i in times.indices.dropLast() {
            let range = TimeRange(start: times[i], end: times[i + 1])
            var layers: [RenderSegment.Layer] = []
            for (t, track) in tracks.enumerated() where !track.hidden {
                while cursors[t] < track.clips.count, track.clips[cursors[t]].end <= range.start { cursors[t] += 1 }
                if cursors[t] < track.clips.count, track.clips[cursors[t]].start <= range.start {
                    layers.append(.init(trackIndex: t, clip: track.clips[cursors[t]]))
                }
            }
            // Two gaps in a row are one gap.
            if layers.isEmpty, let last = out.last, last.layers.isEmpty {
                out[out.count - 1].range = TimeRange(start: last.range.start, end: range.end)
            } else {
                out.append(RenderSegment(range: range, layers: layers))
            }
        }
        return out
    }
}
