import Foundation
import Network

final class NearbyTCP: NearbyStream {
    private let connection: NWConnection
    private let timeout = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
    private var receivedData = false

    private var verification = NearbyVerificationDeadline()

    static func parameters() -> NWParameters {
        let options = NWProtocolTCP.Options()
        // Detect a vanished peer even when both devices are hashing locally.
        // TCP keepalives never enter the ordered v1 message stream.
        options.enableKeepalive = true
        options.keepaliveIdle = 60
        options.keepaliveInterval = 10
        options.keepaliveCount = 3
        return NWParameters(tls: nil, tcp: options)
    }

    func checkingPrefix(_ bytes: Int64) { verification.checking(bytes) }

    init(_ connection: NWConnection) {
        self.connection = connection
        // A graceful close can wait on the same stalled write that triggered this deadline.
        timeout.setEventHandler { [weak connection] in connection?.forceCancel() }
        timeout.resume()
    }

    deinit { timeout.cancel() }

    // Only time outstanding socket operations. Code comparison, file review and local rehashing
    // should not consume this device's read deadline. A peer can still abandon the session.
    func write(_ bytes: Data) async throws {
        timeout.schedule(deadline: .now() + .seconds(verification.seconds(base: 60)))
        defer { timeout.schedule(deadline: .distantFuture) }
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            connection.send(content: bytes, completion: .contentProcessed { error in
                if let error { reply.resume(throwing: error) } else { reply.resume() }
            })
        }
    }

    func read() async throws -> Data {
        timeout.schedule(deadline: .now() + .seconds(verification.seconds(base: receivedData ? 300 : 60)))
        defer { timeout.schedule(deadline: .distantFuture) }
        let bytes: Data = try await withCheckedThrowingContinuation { reply in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 131072) { data, _, _, error in
                if let data, !data.isEmpty { reply.resume(returning: data) }
                else if let error { reply.resume(throwing: error) }
                else { reply.resume(returning: Data()) }
            }
        }
        verification.received()
        receivedData = true
        return bytes
    }
}
