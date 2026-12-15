import Foundation

/// The J, K and L keys of a shuttle (as in Premiere): L plays forward, J backward, K stops.
public enum ShuttleKey: Sendable, CaseIterable { case forward, backward, stop }

public enum Shuttle {
    /// The fastest shuttle speed, either way.
    public static let fastest = 8.0

    /// The playing rate after a key press, from the rate now (0: stopped; negative: backward). Pressing the key of
    /// the way it already plays doubles the speed (1×, 2×, 4×, 8×); the other way's key turns it round at 1×; K
    /// stops.
    public static func rate(after current: Double, pressing key: ShuttleKey) -> Double {
        let current = current.isFinite ? current : 0
        switch key {
        case .stop: return 0
        case .forward: return current >= 1 ? min(current * 2, fastest) : 1
        case .backward: return current <= -1 ? max(current * 2, -fastest) : -1
        }
    }
}
