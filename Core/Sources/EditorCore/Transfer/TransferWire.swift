import Foundation

// How bytes go over one TCP connection (docs/handover/windows-transfer.md, "Wire format"):
//   preamble (8 bytes, initiator only) | handshake frames | encrypted record frames
// Every frame is a 4-byte big-endian length and that many bytes. A record decrypts to one type byte and a body.

public enum TransferWire {
    /// The protocol versions this build speaks.
    public static let supportedVersions: ClosedRange<UInt8> = 1...1
    public static let currentVersion: UInt8 = 1
    /// Bonjour service type.
    public static let serviceType = "_destinova-xfer._tcp"
    /// The largest record body (plaintext without its type byte): 65,518 bytes.
    public static let maxRecordBody = 65_518
    /// The largest frame payload: a record body, its type byte and the 16-byte tag.
    public static let maxFrameLength = maxRecordBody + 1 + 16

    /// What the initiator sends first: "DSTX", the version, three reserved zero bytes. It is also the Noise prologue,
    /// so a changed version fails the handshake instead of being misread.
    public static func preamble(version: UInt8 = currentVersion) -> [UInt8] {
        Array("DSTX".utf8) + [version, 0, 0, 0]
    }

    public enum PreambleError: Error, Equatable {
        case notDestinova
        case unsupportedVersion(UInt8)
    }

    /// The version a preamble asks for, if this build speaks it.
    public static func readPreamble(_ bytes: [UInt8]) throws -> UInt8 {
        guard bytes.count == 8, Array(bytes[0..<4]) == Array("DSTX".utf8), bytes[5] == 0, bytes[6] == 0, bytes[7] == 0
        else { throw PreambleError.notDestinova }
        guard supportedVersions.contains(bytes[4]) else { throw PreambleError.unsupportedVersion(bytes[4]) }
        return bytes[4]
    }

    /// A frame: the length, big-endian, then the bytes.
    public static func frame(_ payload: [UInt8]) -> [UInt8] {
        let n = UInt32(payload.count)
        return [UInt8(n >> 24), UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)] + payload
    }

    /// The highest version both sides speak, from the other side's TXT record (`v`, `vmin`); nil when none.
    public static func negotiate(theirMax: UInt8, theirMin: UInt8) -> UInt8? {
        let high = min(theirMax, supportedVersions.upperBound)
        let low = max(theirMin, supportedVersions.lowerBound)
        return high >= low ? high : nil
    }
}

public enum TransferWireError: Error, Equatable {
    case frameTooLong(Int)
    case unknownRecordType(UInt8)
    case emptyRecord
    case bodyTooLong(Int)
}

/// Collects bytes as they arrive and hands out whole frames.
public struct FrameReader {
    private var buffer: [UInt8] = []
    private var start = 0
    public let maxLength: Int

    public init(maxLength: Int = TransferWire.maxFrameLength) { self.maxLength = maxLength }

    public mutating func append<S: Sequence>(_ bytes: S) where S.Element == UInt8 {
        if start > 0, start >= buffer.count / 2 {
            buffer.removeFirst(start)
            start = 0
        }
        buffer.append(contentsOf: bytes)
    }

    /// Bytes held but not yet handed out.
    public var buffered: Int { buffer.count - start }

    /// The next whole frame's payload, or nil until it has all arrived. Throws for a length over `maxLength`.
    public mutating func next() throws -> [UInt8]? {
        guard buffered >= 4 else { return nil }
        let n = Int(buffer[start]) << 24 | Int(buffer[start + 1]) << 16 | Int(buffer[start + 2]) << 8 | Int(buffer[start + 3])
        guard n <= maxLength else { throw TransferWireError.frameTooLong(n) }
        guard buffered >= 4 + n else { return nil }
        let payload = Array(buffer[(start + 4)..<(start + 4 + n)])
        start += 4 + n
        return payload
    }

    /// Takes exactly `count` raw bytes (the preamble), or nil until they are there.
    public mutating func take(_ count: Int) -> [UInt8]? {
        guard buffered >= count else { return nil }
        defer { start += count }
        return Array(buffer[start..<(start + count)])
    }
}

/// What one record holds.
public enum TransferRecord: Equatable {
    /// A control message (type 0x01): UTF-8 JSON.
    case control(TransferMessage)
    /// File bytes (type 0x02), only between a `chunk` and its `chunkEnd` on a data connection.
    case data([UInt8])

    public static let controlType: UInt8 = 0x01
    public static let dataType: UInt8 = 0x02
}

/// The encrypted channel after the handshake: seals records into frames and opens frames into records. Each
/// direction counts its records from 0 (the Noise nonce); associated data is empty.
public struct SecureChannel {
    private let crypto: TransferCrypto
    private var sender: NoiseCipherState
    private var receiver: NoiseCipherState
    public let handshakeHash: [UInt8]

    public init(crypto: TransferCrypto, keys: NoiseTransportKeys) {
        self.crypto = crypto
        sender = NoiseCipherState(key: keys.send)
        receiver = NoiseCipherState(key: keys.receive)
        handshakeHash = keys.handshakeHash
    }

    /// A whole frame (length included) carrying one control message.
    public mutating func seal(_ message: TransferMessage) throws -> [UInt8] {
        try sealRecord(type: TransferRecord.controlType, body: message.encoded())
    }

    /// A whole frame carrying file bytes (at most `TransferWire.maxRecordBody`).
    public mutating func sealData(_ bytes: [UInt8]) throws -> [UInt8] {
        try sealRecord(type: TransferRecord.dataType, body: bytes)
    }

    public mutating func sealRecord(type: UInt8, body: [UInt8]) throws -> [UInt8] {
        guard body.count <= TransferWire.maxRecordBody else { throw TransferWireError.bodyTooLong(body.count) }
        let ciphertext = try sender.encrypt(crypto, associatedData: [], plaintext: [type] + body)
        return TransferWire.frame(ciphertext)
    }

    /// One frame's payload (as `FrameReader.next` gives it) back to a record.
    public mutating func open(_ payload: [UInt8]) throws -> TransferRecord {
        let plaintext = try receiver.decrypt(crypto, associatedData: [], ciphertext: payload)
        guard let type = plaintext.first else { throw TransferWireError.emptyRecord }
        let body = Array(plaintext.dropFirst())
        switch type {
        case TransferRecord.controlType: return .control(try TransferMessage.decode(body))
        case TransferRecord.dataType: return .data(body)
        default: throw TransferWireError.unknownRecordType(type)
        }
    }
}
