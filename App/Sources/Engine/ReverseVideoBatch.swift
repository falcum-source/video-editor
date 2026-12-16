import EditorCore
import Foundation

/// Decoded pictures held by the reverse pass. Reserve one additional
/// sample for the reader. Decoder and encoder internals are OS-owned.
struct ReverseVideoBatch<Picture> {
    static var budget: Int { 192 * 1024 * 1024 }
    private var frames: [(time: Time, picture: Picture, bytes: Int)] = []
    private var dropped = false
    private var reserved = 0
    private(set) var bytes = 0
    private let limit: Int

    init(limit: Int = Self.budget) { self.limit = limit }

    /// Nominal fps is only a hint. Use a conservative aligned estimate
    /// and enforce the actual padded byte count on every decoded sample.
    static func window(width: Int, height: Int, fps: Double, tenBit: Bool) -> Time {
        let row = ((width * (tenBit ? 2 : 1) + 255) / 256) * 256
        let rows = ((height + 31) / 32) * 32
        let count = max(1, budget / max(1, row * rows * 3 / 2) - 1)
        return Time(seconds: min(2, Double(count) / fps))
    }

    /// A dense VFR burst can exceed the estimate. Keep the newest complete
    /// suffix and read the omitted prefix in the next backwards pass.
    mutating func append(_ picture: Picture, time: Time, cost: Int) -> Bool {
        guard cost > 0, cost <= limit / 2, bytes <= limit - cost else { return false }
        reserved = max(reserved, cost)
        let frame = (time, picture, cost)
        if let last = frames.last, time < last.time {
            frames.insert(frame, at: frames.firstIndex { $0.time > time } ?? frames.count)
        } else {
            frames.append(frame)
        }
        bytes += cost
        while bytes > limit - reserved {
            dropped = true
            bytes -= frames.removeFirst().bytes
        }
        return true
    }

    func resume(before start: Time) -> Time {
        dropped ? (frames.first?.time ?? start) : start
    }

    /// A source picture occupying [pts, after) starts at length − after
    /// in the copy, regardless of frame rate or chunk boundaries.
    mutating func pop(length: Time, after: inout Time) -> (picture: Picture, presentation: Time)? {
        while let frame = frames.popLast() {
            bytes -= frame.bytes
            guard frame.time < after else { continue }
            let presentation = length - after
            after = frame.time
            return (frame.picture, presentation)
        }
        return nil
    }
}
