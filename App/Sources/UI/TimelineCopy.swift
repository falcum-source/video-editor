import EditorCore
import Foundation

/// A copy is only a preview until release. Keep lightweight spans for the whole
/// selection, including linked sound and members outside the current viewport.
struct TimelineCopy {
    struct Landing {
        let start: Time
        let delta: Time
        let videoTracks: Int
        let audioTracks: Int
        let valid: Bool

        func row(for source: Int, kind: TrackKind) -> Int {
            // Video tracks run bottom to top on the timeline.
            source + (kind == .video ? -videoTracks : audioTracks)
        }
    }

    let ids: [UUID]
    let spans: [(row: Int, range: TimeRange)]
    private let first: Time
    private let anchor: Int

    init?(drag: TimelineDrag, ids: [UUID], rows: [Track]) {
        let picked = Set(ids)
        let spans = rows.enumerated().flatMap { row, track in
            track.clips.compactMap { picked.contains($0.id) ? (row, $0.range) : nil }
        }
        guard let anchor = rows.firstIndex(where: { $0.id == drag.originalTrack }),
              let first = spans.map({ $0.1.start }).min(), spans.count == ids.count else { return nil }
        self.ids = ids
        self.spans = spans
        self.first = first
        self.anchor = anchor
    }

    func landing(drag: TimelineDrag, x: CGFloat, row: Int, rows: [Track]) -> Landing {
        // The finger may be holding any member. The engine expects the earliest start.
        let delta = max(-first, drag.target(at: x) - drag.clip.start)
        let video = rows[anchor].kind == .video
        let shift = row - anchor
        let valid = spans.allSatisfy { source, range in
            let kind = rows[source].kind
            let target = source + (kind == rows[anchor].kind ? shift : 0)
            guard rows.indices.contains(target), rows[target].kind == kind, !rows[target].locked else { return false }
            // Sorted clips let us check for a collision without scanning the whole lane.
            let clips = rows[target].clips
            var lo = 0, hi = clips.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if clips[mid].end <= range.start + delta { lo = mid + 1 } else { hi = mid }
            }
            return lo == clips.count || clips[lo].start >= range.end + delta
        }
        return Landing(start: first + delta, delta: delta, videoTracks: video ? -shift : 0,
                       audioTracks: video ? 0 : shift, valid: valid)
    }
}
