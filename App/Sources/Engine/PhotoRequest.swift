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
        try await runStream(discard: discard) { reply, _ in start(reply) }
    }

    /// Abort a streaming request on a local error even if Photos never sends its final callback.
    static func runStream(discard: @escaping @Sendable (Value) -> Void = { _ in },
                          start: (@escaping Reply, @escaping @Sendable (Error) -> Void) -> Stop) async throws -> Value {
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
                let cancel = start({ result in
                    let waiter = request.lock.withLock {
                        defer { request.waiting = nil; request.stop = nil }
                        return request.waiting
                    }
                    if let waiter { waiter.resume(with: result) }
                    else if case .success(let value) = result { discard(value) }
                }, { request.abort($0) })
                let stopped = request.lock.withLock {
                    if request.waiting != nil { request.stop = cancel }
                    return request.cancelled
                }
                if stopped { cancel() }
            }
        } onCancel: {
            request.abort(CancellationError())
        }
    }

    private func abort(_ error: Error) {
        let (continuation, cancel) = lock.withLock {
            cancelled = true
            defer { waiting = nil; stop = nil }
            return (waiting, stop)
        }
        // Cancellation can synchronously trigger another reply. The original error wins.
        cancel?()
        continuation?.resume(throwing: error)
    }
}

/// Stream movie bytes directly to disk. A late chunk after cancellation cannot write to a closed file.
final class PhotoMovieWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var output: FileHandle?
    struct WriteFailure: Error {
        let underlying: Error
    }

    init(url: URL) throws {
        try Data().write(to: url, options: .withoutOverwriting)
        output = try FileHandle(forWritingTo: url)
    }

    func append(_ data: Data) throws {
        try lock.withLock {
            do { try output?.write(contentsOf: data) }
            catch {
                try? output?.close()
                output = nil
                throw WriteFailure(underlying: error)
            }
        }
    }

    func close() throws {
        try lock.withLock {
            defer { output = nil }
            do { try output?.close() }
            catch { throw WriteFailure(underlying: error) }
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

struct PhotoImportReport {
    private var cancelled = 0
    private var problem: String?

    mutating func record(_ error: Error, item: Int) {
        if PhotoImportIssue.cancelled(error) {
            cancelled += 1
        } else if (error as? CocoaError)?.code == .fileWriteOutOfSpace {
            problem = "Storage is full. Free up space before importing more media."
        } else if problem == nil {
            let reason = PhotoImportIssue.needsDownload(error) ? PhotoImportIssue.unavailable : error.localizedDescription
            problem = "Couldn’t add item \(item). \(reason)"
        }
    }

    func message(added: Int, total: Int) -> String? {
        guard problem != nil || cancelled > 0 else { return nil }
        var result = "Added \(added) of \(total) items."
        if cancelled > 0 {
            result += cancelled == 1 ? " Photos cancelled one transfer." : " Photos cancelled \(cancelled) transfers."
        }
        if let problem { result += " " + problem }
        return result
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
