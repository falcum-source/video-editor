import Foundation
import Observation

/// Keep this token with the displayed still. The live file is observed
/// even if no frame, selection or project updates reach the monitor.
@MainActor @Observable
final class ComparisonSourceWatch {
    private(set) var isCurrent = true
    @ObservationIgnored fileprivate var file: MediaFileIdentity.Watch?

    fileprivate init() {}

    fileprivate func invalidate() {
        isCurrent = false
        file = nil
    }
}

extension ComparisonRequest {
    /// Attach before decoding. Opening verifies the descriptor, then a second
    /// path check covers a rename between open and registration. All file I/O
    /// is in MediaFileIdentity's detached workers.
    @MainActor
    func watchSource() async throws -> ComparisonSourceWatch {
        try Task.checkCancellation()
        let token = ComparisonSourceWatch()
        let handle = await revision.watch(url) { [weak token] in
            guard let token, token.isCurrent else { return }
            token.invalidate()
        }
        try Task.checkCancellation()
        guard let handle, token.isCurrent else { throw ComparisonError.sourceChanged }
        token.file = handle
        let current = await MediaFileIdentity.read(url)
        try Task.checkCancellation()
        guard token.isCurrent, current == revision else { throw ComparisonError.sourceChanged }
        return token
    }
}
