import Foundation

/// One coordinator per archive operation. Cancelling a Task alone cannot
/// interrupt File Coordination while a provider is still preparing the file.
enum ArchiveFileAccess {
    enum Mode { case read, publish }

    // Only cancel() crosses threads. The synchronous request and its accessor
    // both run on the worker that coordinates this particular file.
    private final class Request: @unchecked Sendable {
        let coordinator = NSFileCoordinator()
    }

    static func withFile<Value>(at url: URL, mode: Mode, _ use: @escaping (URL) throws -> Value) async throws -> Value {
        let request = Request()
        return try await wait(request: { grant in
            var error: NSError?
            switch mode {
            case .read:
                request.coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &error,
                                               byAccessor: grant)
            case .publish:
                request.coordinator.coordinate(writingItemAt: url, options: [], error: &error, byAccessor: grant)
            }
            return error
        }, cancel: { request.coordinator.cancel() }, use: use)
    }

    /// The synchronous request returns only after its accessor finishes. Keep
    /// staging and security scope alive until then, even on cancellation.
    static func wait<Value>(request: (_ grant: @escaping (URL) -> Void) -> Error?,
                            cancel: @Sendable () -> Void,
                            use: @escaping (URL) throws -> Value) async throws -> Value {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            var outcome: Result<Value, Error>?
            let error = request { url in
                outcome = Result {
                    try Task.checkCancellation()
                    return try use(url)
                }
            }
            // The accessor may have committed a rename before a late Cancel.
            // Losing its receipt here would invite a duplicate import.
            if let outcome { return try outcome.get() }
            try Task.checkCancellation()
            throw error ?? CocoaError(.fileReadUnknown)
        } onCancel: {
            cancel()
        }
    }
}
