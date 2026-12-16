import EditorCore
import Foundation

/// A manual choice belongs to one shot, not to all uses of its recording.
enum DialoguePickPath {
    static func inside(_ box: PictureBox) -> Bool {
        box.width > 0 && box.height > 0 &&
        abs(box.centerX) + box.width / 2 <= 0.5000001 &&
        abs(box.centerY) + box.height / 2 <= 0.5000001
    }

    /// A new face crossing the original box must not become a new anchor.
    /// Stop this direction at the first uncertain step, even if the tracker
    /// later recovers confidence on another subject.
    static func accepts(_ sample: TrackSample, after previous: TrackSample?) -> Bool {
        let box = sample.box
        guard inside(box), sample.confidence >= 0.5 else { return false }
        guard let previous else { return true }
        let dt = abs((sample.time - previous.time).seconds)
        let before = previous.box
        guard dt > 0, dt <= 0.25,
              abs(box.centerX - before.centerX) <= min(0.12, 0.012 + 1.6 * dt),
              abs(box.centerY - before.centerY) <= min(0.12, 0.012 + 1.6 * dt) else { return false }
        return box.overlap(before) >= 0.25
    }

    /// Tracking keys use source boundaries, including on reversed footage.
    /// The decode-only one-tick shift in Probe.source must not move these keys.
    static func times(_ probes: [DialogueTracking.Probe], clip: Clip) -> [Time?] {
        probes.map { probe in
            guard probe.target == clip, clip.range.contains(probe.time) else { return nil }
            return clip.sourceTime(at: probe.time)
        }
    }

    /// Include neighbours to interpolate at both ends of the requested span.
    static func range(_ times: [Time?], anchor: Time, in shot: TimeRange) -> TimeRange? {
        let requested = times.compactMap { $0 }
        guard let low = requested.min(), let high = requested.max() else { return nil }
        let pad = Time(seconds: 0.125)
        return TimeRange(start: max(shot.start, min(anchor, low - pad)),
                         end: min(shot.end, max(anchor, high + pad)))
    }

    static func boxes(_ path: TrackedPath, at times: [Time?]) -> [PictureBox?] {
        let span = path.span
        return times.map { t in
            // TrackedPath normally holds the endpoints forever. Once the
            // speaker leaves, leave placement to the caption fallback.
            guard let t, span?.contains(t) == true else { return nil }
            return path.box(at: t)
        }
    }
}
