import EditorCore
import Foundation

/// One group of timeline views watching the same stream or mix. Cancellation
/// can arrive from a recycled view while a worker is inside AVAssetReader.
final class WaveformViewers {
    private let lock = NSLock()
    private var count = 1

    var active: Bool { lock.withLock { count > 0 } }
    func join() -> Bool {
        lock.withLock {
            guard count > 0 else { return false }
            count += 1
            return true
        }
    }
    func detach() { lock.withLock { count -= 1 } }
}

/// Protected by the cache lock. A stream can be needed by a visible clip, a
/// mix of several microphones, and an explicit analysis at the same time.
struct WaveformReads<Key: Hashable> {
    typealias Completion = (Waveform?) -> Void

    enum Client {
        case analysis
        case timeline(WaveformViewers)
        case mix(Job)
    }

    final class Job {
        fileprivate var stopped = false
        fileprivate var clients: [(Client, Completion)] = []

        private var wanted: Bool {
            !stopped && clients.contains { client, _ in
                switch client {
                case .analysis: return true
                case .timeline(let viewers): return viewers.active
                case .mix(let mix): return mix.wanted
                }
            }
        }

        /// A view can remount between two packets and keep the same read.
        /// Once a packet is skipped, a new request must start fresh, including
        /// any mix waiting for this component.
        func stopIfUnused() -> Bool {
            guard !wanted else { return false }
            stopped = true
            for case (.mix(let mix), _) in clients { mix.stopped = true }
            return true
        }
    }

    private var pending: [Key: Job] = [:]

    /// nil when this consumer joined an existing read.
    mutating func start(_ key: Key, for client: Client, completion: @escaping Completion) -> Job? {
        if let job = pending[key], !job.stopped {
            if case .timeline = client {
                // A new group replaced a fully detached group. Never retain
                // a chain of dead receivers while panning one long recording.
                job.clients.removeAll { request, _ in
                    if case .timeline(let viewers) = request { return !viewers.active }
                    return false
                }
            }
            job.clients.append((client, completion))
            return nil
        }
        let job = Job()
        job.clients.append((client, completion))
        pending[key] = job
        return job
    }

    /// Even a retired read must release its mix's DispatchGroup. It must
    /// never finish or negatively cache the next generation of this key.
    mutating func finish(_ key: Key, job: Job) -> (current: Bool, callbacks: [Completion]) {
        let current = pending[key] === job
        if current { pending[key] = nil }
        let callbacks = job.clients.map { $0.1 }
        job.clients.removeAll()
        return (current && !job.stopped, callbacks)
    }
}
