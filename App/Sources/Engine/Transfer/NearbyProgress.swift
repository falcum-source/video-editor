import EditorCore
import Foundation

/// Progress always uses the full file as its denominator. Rechecking the retained
/// prefix advances the same counter as transferring the remainder.
struct NearbyProgress: Equatable, Sendable {
    let bytes: Int64
    let size: Int64
    let checking: Bool
    var fraction: Double { size == 0 ? 1 : Double(bytes) / Double(size) }

    /// Run on the file worker, before crossing to the main actor. Always show a new
    /// file, the first completed chunk, the transition out of resume, and the end.
    struct Meter {
        private let size: Int64
        private let retained: Int64
        private var last: ContinuousClock.Instant?

        init(size: Int64, resumedChunks: Int) {
            self.size = size
            retained = min(size, Int64(resumedChunks) * Int64(TransferPlan.defaultChunkSize))
        }

        mutating func sample(_ bytes: Int64, at now: ContinuousClock.Instant = .now) -> NearbyProgress? {
            if let last, bytes != size, bytes != retained, bytes != Int64(TransferPlan.defaultChunkSize),
               now - last < .milliseconds(100) { return nil }
            last = now
            return NearbyProgress(bytes: bytes, size: size,
                                  checking: bytes < retained || (retained == size && size > 0))
        }
    }
}
