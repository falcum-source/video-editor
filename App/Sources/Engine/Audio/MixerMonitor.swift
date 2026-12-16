import EditorCore
import Foundation
import os

/// One Touch pass for a player's preview taps. Never attached to exports.
/// Tokens prevent a late cancel callback from clearing a newer pass.
final class MixerMonitor: @unchecked Sendable {
    struct Value: Sendable {
        let strip: MixStrip
        let parameter: MixAutomationParameter
        let amount: Double

        var gain: Double? { parameter == .volume ? amount : nil }
        var pan: Double? { parameter == .pan ? amount : nil }
    }

    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var owner: UUID?
    private var current: Value?

    init() {
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    func begin() -> UUID {
        let token = UUID()
        os_unfair_lock_lock(lock)
        owner = token
        current = nil
        os_unfair_lock_unlock(lock)
        return token
    }

    func set(_ amount: Double, strip: MixStrip, parameter: MixAutomationParameter, token: UUID) {
        guard amount.isFinite, parameter == .volume || strip != .master else { return }
        let range = parameter == .volume ? Mixer.volumeRange : Mixer.panRange
        let value = Value(strip: strip, parameter: parameter, amount: min(range.upperBound, max(range.lowerBound, amount)))
        os_unfair_lock_lock(lock)
        if owner == token { current = value }
        os_unfair_lock_unlock(lock)
    }

    func end(_ token: UUID) {
        os_unfair_lock_lock(lock)
        if owner == token {
            owner = nil
            current = nil
        }
        os_unfair_lock_unlock(lock)
    }

    /// Read once per audio block. If the UI is writing now, hold the
    /// previous value for one block instead of blocking or dropping audio.
    func read(previous: Value?) -> Value? {
        guard os_unfair_lock_trylock(lock) else { return previous }
        let result = current
        os_unfair_lock_unlock(lock)
        return result
    }
}
