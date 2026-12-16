import Foundation
import EditorCore

/// Used serially by one transfer task. There is only one outstanding read or write.
final class NearbyLink {
    private let stream: NearbyStream
    private let crypto = CryptoKitTransferCrypto()
    private var reader = EditorCore.FrameReader()
    private var channel: SecureChannel?
    private(set) var supportsBatch = false
    private let invalid = TransferPlan.Failure.invalid

    let beginFinalization: () async throws -> Void

    init(_ stream: NearbyStream, beginFinalization: @escaping () async throws -> Void = {}) {
        self.stream = stream
        self.beginFinalization = beginFinalization
    }

    func checkingPrefix(_ bytes: Int64) {
        if bytes > 0 { stream.checkingPrefix(bytes) }
    }

    private func write(_ bytes: [UInt8]) async throws {
        try Task.checkCancellation()
        try await stream.write(Data(bytes))
    }

    private func fill() async throws {
        try Task.checkCancellation()
        let data = try await stream.read()
        guard !data.isEmpty else { throw invalid }
        reader.append(data)
    }

    private func frame() async throws -> [UInt8] {
        while true {
            if let bytes = try reader.next() { return bytes }
            try await fill()
        }
    }

    func send(_ message: TransferMessage) async throws {
        guard let bytes = try channel?.seal(message) else { throw invalid }
        try await write(bytes)
    }

    func sendData(_ bytes: [UInt8]) async throws {
        guard let frame = try channel?.sealData(bytes) else { throw invalid }
        try await write(frame)
    }

    func receive() async throws -> TransferRecord {
        let bytes = try await frame()
        guard let record = try channel?.open(bytes) else { throw invalid }
        return record
    }

    func message() async throws -> TransferMessage {
        guard case .control(let value) = try await receive() else { throw invalid }
        return value
    }

    func pair(sending: Bool, confirm: @escaping (String) async throws -> Void) async throws {
        let key = crypto.randomPrivateKey()
        let id = TransferEncoding.hex(Array(crypto.sha256(try crypto.publicKey(of: key)).prefix(16)))
        let hello = TransferHello(name: "Destinova", id: id, platform: "ios", app: "1",
                                  role: sending ? .control : nil, features: [TransferBatch.feature])
        let payload = try TransferMessage.hello(hello).encoded()
        let header = TransferWire.preamble()
        var handshake = try NoiseHandshake(role: sending ? .initiator : .responder, crypto: crypto,
                                           staticPrivateKey: key, prologue: header)
        if sending {
            try await write(header + TransferWire.frame(try handshake.writeMessage()))
        } else {
            while reader.buffered < header.count { try await fill() }
            guard reader.take(header.count) == header,
                  try handshake.readMessage(await frame()).isEmpty else { throw invalid }
            try await write(TransferWire.frame(try handshake.writeMessage(payload: payload)))
        }
        let peer = try handshake.readMessage(await frame())
        guard case .hello(let info) = try TransferMessage.decode(peer),
              info.role == (sending ? nil : .control),
              let remote = handshake.remoteStaticKey,
              info.id == TransferEncoding.hex(Array(crypto.sha256(remote).prefix(16))) else { throw invalid }
        if sending { try await write(TransferWire.frame(try handshake.writeMessage(payload: payload))) }
        let keys = try handshake.split()
        supportsBatch = info.features.contains(TransferBatch.feature)
        channel = SecureChannel(crypto: crypto, keys: keys)
        // Commit first so neither party can search for a matching code after seeing the other's nonce.
        let local = crypto.randomBytes(32)
        let value = TransferPairValue(v: TransferEncoding.hex(local))
        let sender: [UInt8], receiver: [UInt8]
        if sending {
            try await send(.pairCommit(.init(v: TransferEncoding.hex(crypto.sha256(keys.handshakeHash + local)))))
            guard case .pairNonce(let n) = try await message(), let bytes = TransferEncoding.bytes(hex: n.v),
                  bytes.count == 32 else { throw invalid }
            try await send(.pairReveal(value))
            sender = local
            receiver = bytes
        } else {
            guard case .pairCommit(let commit) = try await message() else { throw invalid }
            try await send(.pairNonce(value))
            guard case .pairReveal(let n) = try await message(), let bytes = TransferEncoding.bytes(hex: n.v),
                  bytes.count == 32, commit.v == TransferEncoding.hex(crypto.sha256(keys.handshakeHash + bytes))
            else { throw invalid }
            sender = bytes
            receiver = local
        }
        try await confirm(TransferPlan.code(hash: keys.handshakeHash, sender: sender, receiver: receiver))
        try await send(.pairConfirm(.init(ok: true)))
        guard try await message() == .pairConfirm(.init(ok: true)) else { throw invalid }
    }
}

/// A single ordered byte stream. An empty read means the peer closed.
protocol NearbyStream: AnyObject {
    func checkingPrefix(_ bytes: Int64)
    func write(_ bytes: Data) async throws
    func read() async throws -> Data
}
