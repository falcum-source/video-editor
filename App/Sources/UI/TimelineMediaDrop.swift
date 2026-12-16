import EditorCore
import Foundation

/// Resolve the primary clip first, just like Project.insert(.nearestFree).
/// Linked sound can use another empty audio lane without moving its picture.
struct TimelineMediaDrop {
    struct Landing: Equatable {
        let track: UUID
        let start: Time
    }

    let kind: TrackKind
    let duration: Time
    let rate: FrameRate
    private let lanes: [Lane]

    init?(project: Project, item: UUID, media: MediaItem) {
        let kind = Project.trackKind(for: media.kind)
        let tracks = project.tracks.filter { ProjectItemTransfer.accepts($0, kind: kind) }
        guard let track = tracks.first else { return nil }
        // Ask the engine once for the actual duration. This also rejects
        // recursive sequences and respects subclip limits and first-video FPS.
        var probe = project
        probe.matchFirstVideo(media)
        // Only the inserted length matters. A scratch lane avoids copying
        // thousands of existing clips when the probe adds its first clip.
        probe.tracks = [Track(id: track.id, kind: track.kind, name: track.name)]
        guard let placed = try? probe.insert(item: item, inTrack: track.id, at: .zero, linkSound: false) else { return nil }
        self.kind = kind
        duration = placed.duration
        rate = probe.settings.frameRate
        lanes = tracks.map { Lane(track: $0, duration: placed.duration) }
    }

    func landing(at time: Time, track: UUID?) -> Landing? {
        let desired = max(.zero, rate.snap(time))
        var best: Landing?
        for lane in lanes where track == nil || lane.id == track {
            let candidate = Landing(track: lane.id, start: lane.nearest(desired))
            if track != nil || candidate.start == desired { return candidate }
            if let best, abs(best.start.flicks - desired.flicks) <= abs(candidate.start.flicks - desired.flicks) {
                continue
            }
            best = candidate
        }
        return best
    }

    /// Cache legal start ranges once per drag. Searching every clip on
    /// every pointer update stutters during a scroll on long timelines.
    private struct Lane {
        let id: UUID
        var gaps = [ClosedRange<Time>]()

        init(track: Track, duration: Time) {
            id = track.id
            var cursor = Time.zero
            for clip in track.clips {
                if clip.start - cursor >= duration { gaps.append(cursor...(clip.start - duration)) }
                cursor = max(cursor, clip.end)
            }
            gaps.append(cursor...Time(flicks: .max))
        }

        func nearest(_ time: Time) -> Time {
            var low = 0, high = gaps.count - 1
            while low < high {
                let mid = (low + high) / 2
                if gaps[mid].upperBound < time { low = mid + 1 } else { high = mid }
            }
            let next = max(time, gaps[low].lowerBound)
            guard low > 0 else { return next }
            let previous = gaps[low - 1].upperBound
            return time - previous <= next - time ? previous : next
        }
    }
}
