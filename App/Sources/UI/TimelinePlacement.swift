import EditorCore
import Foundation

/// Preview copies and multi-clip moves until release. Keep lightweight spans for the whole
/// selection, including linked sound and members outside the current viewport.
struct TimelinePlacement {
    struct Landing: Equatable {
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

    struct Preview: Equatable {
        let drop: Landing
        let valid: Bool
        let bounds: CGRect
        let pointsPerSecond: CGFloat
        let rowHeight: CGFloat
    }

    private struct Lane {
        let row: Int
        let kind: TrackKind
        let spans: [TimeRange]
    }

    let ids: [UUID]
    let copying: Bool
    private let occupied: [[TimeRange]]
    let sourceLocked: Bool
    private let moving: [Lane]
    private let first: Time
    private let anchor: Int

    init?(drag: TimelineDrag, ids: [UUID], rows: [Track], copying: Bool) {
        let picked = Set(ids)
        guard picked.contains(drag.clip.id), let anchor = rows.firstIndex(where: { $0.id == drag.originalTrack })
        else { return nil }
        // A move vacates its old slots. A copy must fit alongside the originals.
        var moving: [Lane] = []
        var occupied: [[TimeRange]] = []
        for (row, track) in rows.enumerated() {
            var selected: [TimeRange] = []
            var fixed: [TimeRange] = []
            for clip in track.clips {
                let include = picked.contains(clip.id)
                if include { selected.append(clip.range) }
                if copying || !include { fixed.append(clip.range) }
            }
            if !selected.isEmpty { moving.append(Lane(row: row, kind: track.kind, spans: selected)) }
            occupied.append(fixed)
        }
        guard moving.reduce(0, { $0 + $1.spans.count }) == ids.count,
              let first = moving.compactMap({ $0.spans.first?.start }).min() else { return nil }
        self.copying = copying
        sourceLocked = !copying && moving.contains { rows[$0.row].locked }
        self.occupied = occupied
        self.ids = ids
        self.moving = moving
        self.first = first
        self.anchor = anchor
    }

    func landing(drag: TimelineDrag, x: CGFloat, row: Int, rows: [Track]) -> Landing {
        // The finger may be holding any member. The engine expects the earliest start.
        let delta = max(-first, drag.target(at: x) - drag.clip.start)
        let video = rows[anchor].kind == .video
        let shift = row - anchor
        let valid = !sourceLocked && moving.allSatisfy { lane in
            let target = lane.row + (lane.kind == rows[anchor].kind ? shift : 0)
            guard rows.indices.contains(target), rows[target].kind == lane.kind, !rows[target].locked else { return false }
            return fits(lane.spans, by: delta, between: occupied[target])
        }
        return Landing(start: first + delta, delta: delta, videoTracks: video ? -shift : 0,
                       audioTracks: video ? 0 : shift, valid: valid)
    }

    // Both lists are sorted and disjoint within each lane. Skip whole runs before
    // the opposite list's next clip, including exact edge contacts on either side.
    private func fits(_ spans: [TimeRange], by delta: Time, between fixed: [TimeRange]) -> Bool {
        var move = 0, stay = 0
        while move < spans.count && stay < fixed.count {
            let start = spans[move].start + delta
            stay = firstIndex(in: fixed, from: stay) { $0.end > start }
            guard stay < fixed.count else { break }
            let edge = fixed[stay].start
            guard spans[move].end + delta <= edge else { return false }
            move = firstIndex(in: spans, from: move + 1) { $0.end + delta > edge }
        }
        return true
    }

    // Collision checks include distant clips. Only the ghost bars need to
    // follow the visible window, including one-point bars at very low zoom.
    func preview(_ drop: Landing, in bounds: CGRect, scale: TimelineScale, rowHeight: CGFloat,
                 draw: (TimeRange, Int) -> Void) {
        let padding = bounds.width / 2
        for lane in moving {
            let row = drop.row(for: lane.row, kind: lane.kind)
            let y = CGFloat(row) * rowHeight
            guard y + rowHeight >= bounds.minY, y <= bounds.maxY else { continue }
            let start = firstIndex(in: lane.spans, from: 0) { padding + scale.x($0.end + drop.delta) >= bounds.minX - 1 }
            for span in lane.spans[start...] {
                let time = span.start + drop.delta
                if padding + scale.x(time) > bounds.maxX { break }
                draw(TimeRange(start: time, duration: span.duration), row)
            }
        }
    }

    private func firstIndex(in spans: [TimeRange], from index: Int, matching: (TimeRange) -> Bool) -> Int {
        // Most alternating gaps and small selections only need the next clip.
        if index == spans.count || matching(spans[index]) { return index }
        var lo = index + 1, hi = spans.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if matching(spans[mid]) { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }
}
