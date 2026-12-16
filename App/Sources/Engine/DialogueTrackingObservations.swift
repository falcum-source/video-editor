import EditorCore
import Foundation

extension DialogueTracking {
    enum Detection: Sendable {
        case head(PictureBox)
        case empty        // Both Vision requests succeeded and found nobody.
        case blocked      // Ambiguous, low confidence or unreadable.
        case supplied(PictureBox?)
    }

    /// A saved speaker path takes precedence over an unrelated visible face.
    /// Its clock is the sequence, even on a reversed or repeated source clip.
    /// Like a Vision observation, its box is in the upright source picture.
    static func suppliedPath(for cue: Clip, style: CaptionStyle?) -> TrackedPath? {
        guard let style, style.followSpeaker, let words = cue.title?.words,
              let speaker = words.first?.speaker, words.allSatisfy({ $0.speaker == speaker }) else { return nil }
        return style.speakerStyles.first { $0.speaker == speaker }?.followPath
    }

    static func suppliedHead(_ path: TrackedPath, at probe: Probe,
                             previous: Probe? = nil, next: Probe? = nil) -> PictureBox? {
        let time = probe.time
        guard let shot = probe.target, path.span?.contains(time) == true else { return nil }
        // TrackedPath.box holds endpoints and bridges losses by default.
        // Require reliable evidence on both sides, within this same shot.
        let samples = path.samples
        var lo = 0, hi = samples.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if samples[mid].time < time { lo = mid + 1 } else { hi = mid }
        }
        let right = samples[lo]
        let left = right.time == time ? right : samples[lo - 1]
        guard shot.range.contains(left.time), shot.range.contains(right.time),
              left.confidence >= 0.5, right.confidence >= 0.5,
              right.time.seconds - left.time.seconds <= 0.28,
              abs(left.box.centerX - right.box.centerX) < 0.17,
              abs(left.box.centerY - right.box.centerY) < 0.20 else { return nil }
        // A path can be denser than the generated keys. If it reports
        // loss between probes, keep both surrounding keys at home.
        if let previous, previous.caption == probe.caption, previous.target?.id == shot.id {
            var i = lo
            while i > 0, samples[i - 1].time > previous.time {
                i -= 1
                guard samples[i].confidence >= 0.5 else { return nil }
            }
        }
        if let next, next.caption == probe.caption, next.target?.id == shot.id {
            var i = lo
            while i < samples.count, samples[i].time < next.time {
                guard samples[i].confidence >= 0.5 else { return nil }
                i += 1
            }
        }
        return path.box(at: time)
    }

    /// A sole visible face isn't an identity. Never switch to a new face
    /// through an occlusion in the same cue. One empty frame between nearly
    /// identical detections is a detector blink, not a trip to the bottom.
    static func heads(_ detections: [Detection], plan: Plan) -> [PictureBox?] {
        var result = [PictureBox?](repeating: nil, count: detections.count)
        var last: PictureBox?
        var blocked = false
        for (i, probe) in plan.probes.enumerated() {
            if i == 0 || probe.caption != plan.probes[i - 1].caption || probe.target?.id != plan.probes[i - 1].target?.id {
                last = nil
                blocked = false
            }
            guard !blocked, probe.target != nil else { continue }
            switch detections[i] {
            case .supplied(let head):
                result[i] = head
            case .head(let head):
                if let last, abs(head.centerX - last.centerX) >= 0.17 || abs(head.centerY - last.centerY) >= 0.20 {
                    blocked = true
                    continue
                }
                last = head
                result[i] = head
            case .blocked:
                blocked = true
            case .empty:
                guard let last else { continue }
                guard i >= 2, i + 2 < detections.count,
                      case .head(let before) = detections[i - 2],
                      case .head(let after) = detections[i + 2],
                      case .head(let next) = detections[i + 1],
                      plan.probes[(i - 2)...(i + 2)].allSatisfy({
                          $0.caption == probe.caption && $0.target?.id == probe.target?.id
                      }),
                      before.overlap(last) >= 0.5, next.overlap(after) >= 0.5,
                      (plan.probes[i + 1].time - plan.probes[i - 1].time).seconds <= 0.4,
                      last.overlap(next) >= 0.8 else {
                    blocked = true
                    continue
                }
                result[i] = last
            }
        }
        return result
    }
}
