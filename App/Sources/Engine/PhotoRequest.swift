import Foundation

/// Photos can deliver a result before returning its request ID, after cancellation, or
/// never after cancellation. Complete the wait once, without calling Photos under a lock.
final class PhotoRequest<Value: Sendable>: @unchecked Sendable {
    typealias Reply = @Sendable (Result<Value, Error>) -> Void
    typealias Stop = @Sendable () -> Void
    private let lock = NSLock()
    private var waiting: CheckedContinuation<Value, Error>?
    private var stop: Stop?
    private var cancelled = false

    static func run(discard: @escaping @Sendable (Value) -> Void = { _ in },
                    start: (@escaping Reply) -> Stop) async throws -> Value {
        let request = PhotoRequest()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let ready = request.lock.withLock {
                    if request.cancelled { return false }
                    request.waiting = continuation
                    return true
                }
                guard ready else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let cancel = start { result in
                    let waiter = request.lock.withLock {
                        defer { request.waiting = nil; request.stop = nil }
                        return request.waiting
                    }
                    if let waiter { waiter.resume(with: result) }
                    else if case .success(let value) = result { discard(value) }
                }
                let stopped = request.lock.withLock {
                    if request.waiting != nil { request.stop = cancel }
                    return request.cancelled
                }
                if stopped { cancel() }
            }
        } onCancel: {
            let (waiting, stop) = request.lock.withLock {
                request.cancelled = true
                defer { request.waiting = nil; request.stop = nil }
                return (request.waiting, request.stop)
            }
            stop?()
            waiting?.resume(throwing: CancellationError())
        }
    }
}

/// Stream movie bytes directly to disk. A late chunk after cancellation cannot write to a closed file.
final class PhotoMovieWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var output: FileHandle?
    private var failure: Error?

    init(url: URL) throws {
        try Data().write(to: url, options: .withoutOverwriting)
        output = try FileHandle(forWritingTo: url)
    }

    func append(_ data: Data) {
        lock.withLock {
            guard failure == nil else { return }
            do { try output?.write(contentsOf: data) }
            catch { failure = error }
        }
    }

    func close() throws {
        try lock.withLock {
            defer { output = nil }
            try output?.close()
            if let failure { throw failure }
        }
    }
}

enum PhotoImportIssue {
    static func cancelled(_ error: Error) -> Bool {
        let ns = error as NSError
        return error is CancellationError || (ns.domain == NSCocoaErrorDomain && ns.code == NSUserCancelledError)
            || (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled)
    }

    static var unavailable: String {
        "Open the item in Photos and download the original from iCloud, then try again."
    }

    static func needsDownload(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        for _ in 0..<5 {
            guard let e = current else { break }
            if e.domain == NSURLErrorDomain ||
                (e.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(e.code)) {
                return true
            }
            current = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

}

enum ImportGeometry {
    /// The absolute extent of the transformed rectangle. Transforming just its diagonal
    /// can cancel one side for rotated or mirrored footage. Translation does not affect size.
    static func upright(width: Double, height: Double, a: Double, b: Double, c: Double, d: Double)
        -> (width: Int, height: Int)? {
        guard width > 0, height > 0,
              let w = Int(exactly: (width * abs(a) + height * abs(c)).rounded()),
              let h = Int(exactly: (width * abs(b) + height * abs(d)).rounded()),
              w > 0, h > 0 else { return nil }
        return (w, h)
    }
}
