import EditorCore
import Foundation

/// Progress always uses the full file as its denominator. Rechecking the retained
/// prefix advances the same counter as transferring the remainder.
struct NearbyProgress: Equatable, Sendable {
    let bytes: Int64
    let size: Int64
    let checking: Bool
    var checkedPrefix = false
    var fraction: Double { size == 0 ? 1 : Double(bytes) / Double(size) }

    /// Run on the file worker, before crossing to the main actor. Always show a new
    /// file, the first completed chunk, the transition out of resume, and the end.
    struct Meter {
        private let size: Int64
        let retained: Int64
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
                                  checking: bytes < retained || (retained == size && size > 0),
                                  checkedPrefix: retained > 0 && bytes == retained)
        }
    }
}

/// A peer rehashing the accepted prefix can be silent much longer than an
/// ordinary TCP read. Cover only that gap, using one continuous budget until
/// peer traffic returns. Buffered writes do not prove the other disk is done.
struct NearbyVerificationDeadline {
    private static let bytesPerSecond: Int64 = 32 << 20
    private static let maximum: Int64 = 2 * 60 * 60 * bytesPerSecond
    private var began: ContinuousClock.Instant?
    private var expected: Int64 = 0

    mutating func checking(_ bytes: Int64, at now: ContinuousClock.Instant = .now) {
        guard bytes > 0 else { return }
        if began == nil { began = now }
        expected = min(Self.maximum, expected + min(Self.maximum, bytes))
    }

    func seconds(base: Int, at now: ContinuousClock.Instant = .now) -> Int {
        guard let began else { return base }
        let elapsed = max(0, (now - began).components.seconds)
        return base + Int(max(0, expected / Self.bytesPerSecond - elapsed))
    }

    mutating func received() {
        began = nil
        expected = 0
    }
}
