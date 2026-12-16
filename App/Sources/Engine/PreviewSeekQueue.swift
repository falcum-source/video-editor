import EditorCore

/// Keep only the newest target while the decoder is busy. Returning to the exact
/// frame already on its way also removes a queued jump elsewhere.
struct PreviewSeekQueue {
    struct Request {
        let target: Time
        let scrubbing: Bool
    }

    private(set) var inFlight = false
    private(set) var exactTarget: Time?
    private(set) var pending: Request?

    /// True when the caller should start a new seek immediately.
    mutating func begin(_ target: Time, scrubbing: Bool = false, near: Bool = false) -> Bool {
        guard !inFlight else {
            pending = target == exactTarget ? nil : Request(target: target, scrubbing: scrubbing)
            return false
        }
        inFlight = true
        exactTarget = near ? nil : target
        return true
    }

    /// A changed composition still needs its own redraw at the same time.
    mutating func invalidatePicture() { exactTarget = nil }

    mutating func complete() -> Request? {
        defer { self = PreviewSeekQueue() }
        return pending
    }
}
