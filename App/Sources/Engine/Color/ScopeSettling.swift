import Foundation

/// Two observations of the same paused frame trigger a single fallback draw.
/// If the user scrubs while that draw is busy only the last position matters.
struct ScopeSettling<Position: Equatable> {
    private(set) var position: Position?
    private(set) var settled = false
    private var active: Int?
    private var generation = 0

    mutating func invalidate() {
        generation &+= 1
        position = nil
        settled = false
    }

    mutating func observe(_ next: Position?) -> Int? {
        if next != position {
            invalidate()
            position = next
            return nil
        }
        guard next != nil, !settled, active == nil else { return nil }
        active = generation
        return generation
    }

    mutating func finish(_ token: Int, current: Position?) -> Bool {
        guard active == token else { return false }
        active = nil
        guard generation == token, position == current, current != nil else { return false }
        settled = true
        return true
    }
}
