import EditorCore
import Foundation

/// Only used on the compositor's drawing queue. Read a decoder buffer and
/// prepare the stabilised image only if that exact small copy is missing.
final class MotionFieldCache<Sample, Field> {
    struct Shot: Equatable {
        let clipID: UUID
        let loadID: UUID
        let orientation: UInt32
        let sourceTime: Time
        let stabilization: Stabilization?
        let width: Int
        let height: Int
    }

    private struct Pair: Equatable {
        let before: Shot
        let now: Shot
        let quality: Int
    }

    private var shots: [(Shot, Sample)] = []
    private var fields: [(Pair, Field)] = []

    func field(before: Shot, now: Shot, quality: Int,
               read: (Shot, _ previous: Bool) -> Sample?,
               measure: (_ now: Sample, _ before: Sample) -> Field?) -> Field? {
        let key = Pair(before: before, now: now, quality: quality)
        if let kept = fields.first(where: { $0.0 == key }) { return kept.1 }

        func sample(_ shot: Shot, previous: Bool) -> Sample? {
            if let kept = shots.first(where: { $0.0 == shot }) { return kept.1 }
            guard let small = read(shot, previous) else { return nil }
            shots.append((shot, small))
            if shots.count > 8 { shots.removeFirst() }
            return small
        }

        guard let a = sample(before, previous: true), let b = sample(now, previous: false),
              let field = measure(b, a) else { return nil }
        fields.append((key, field))
        if fields.count > 4 { fields.removeFirst() }
        return field
    }
}
