import Foundation

/// Coalesce refreshes of the whole player. The playhead clock itself
/// still publishes every tick. All calls run on the main thread.
struct PlayheadAnnouncements {
    enum Action: Equatable {
        case send, pending, schedule(TimeInterval)
    }

    private let interval: TimeInterval
    private var next = -TimeInterval.infinity
    private var scheduled: TimeInterval?

    init(interval: TimeInterval) { self.interval = interval }

    mutating func changed(at now: TimeInterval, playing: Bool) -> Action {
        guard playing, now < next else {
            scheduled = nil
            next = now + interval
            return .send
        }
        guard scheduled == nil else { return .pending }
        scheduled = next
        return .schedule(next)
    }

    /// A display refresh can beat an overdue callback on a busy main
    /// queue. Don't publish twice or consume a newer callback's slot.
    mutating func fire(_ deadline: TimeInterval, at now: TimeInterval) -> Bool {
        guard scheduled == deadline else { return false }
        scheduled = nil
        next = now + interval
        return true
    }

    mutating func cancel() { scheduled = nil }
}
