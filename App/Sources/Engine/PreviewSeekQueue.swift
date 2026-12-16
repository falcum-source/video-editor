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
    private var approximateTarget: Time?

    /// Playback must start at the requested edit, not at a nearby keyframe.
    /// Supersede even the last tolerant scrub; keep an exact seek already
    /// going to the right place. A newer scrub or jump always wins.
    var playbackRetarget: Time? { pending?.target ?? approximateTarget }

    /// True when the caller should start a new seek immediately.
    mutating func begin(_ target: Time, scrubbing: Bool = false, near: Bool = false) -> Bool {
        guard !inFlight else {
            pending = target == exactTarget ? nil : Request(target: target, scrubbing: scrubbing)
            return false
        }
        inFlight = true
        exactTarget = near ? nil : target
        approximateTarget = near ? target : nil
        return true
    }

    /// A moving picture is no longer guaranteed to show the exact target.
    mutating func invalidatePicture() { exactTarget = nil }

    /// The caller tracks the newest requested time, including any change
    /// in the last drawable frame. Multiple redraws need only one exact seek.
    mutating func redrawIfBusy(at target: Time) -> Bool {
        guard inFlight else { return false }
        invalidatePicture()
        pending = Request(target: target, scrubbing: false)
        return true
    }

    mutating func complete() -> Request? {
        defer { self = PreviewSeekQueue() }
        return pending
    }
}
