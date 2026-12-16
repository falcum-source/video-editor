import Foundation

/// AVAssetWriter may stop asking for samples as soon as an append fails.
/// Wake the worker on the first failure even if other inputs never run again.
/// Each input's serial queue checks isOpen before touching its reader/writer.
final class MediaWriterInputs: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private var open: Set<Int>
    private var failure: Error?

    init(count: Int) {
        precondition(count > 0)
        open = Set(0..<count)
    }

    func isOpen(_ input: Int) -> Bool {
        lock.withLock { failure == nil && open.contains(input) }
    }

    func finish(_ input: Int) {
        lock.withLock {
            guard failure == nil, open.remove(input) != nil else { return }
            if open.isEmpty { done.signal() }
        }
    }

    func fail(_ error: Error) {
        lock.withLock {
            guard failure == nil else { return }
            failure = error
            done.signal()
        }
    }

    /// The timeout polls external cancellation and terminal AV states only.
    /// There is no elapsed-time limit on a slow but healthy encode.
    func wait(poll: DispatchTimeInterval = .milliseconds(100), interrupted: () -> Error?) throws {
        while done.wait(timeout: .now() + poll) == .timedOut {
            if let error = interrupted() { fail(error) }
        }
        if let error = lock.withLock({ failure }) { throw error }
        if let error = interrupted() { fail(error); throw error }
    }
}
