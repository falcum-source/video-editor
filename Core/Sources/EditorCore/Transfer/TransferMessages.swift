import Foundation

// The control messages (record type 0x01): one JSON object each, with its type in "t". Field names are short and
// fixed; docs/transfer-protocol.md lists them. Unknown fields are ignored and unknown types decode as `.unknown`,
// so a later version can add both.

/// What a file is, so the receiving app knows where it goes. Unknown values read as `.other`.
public enum TransferFileKind: String, Codable, CaseIterable, Sendable {
    case video, image, gif, audio, project, other

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = TransferFileKind(rawValue: raw) ?? .other
    }

    /// From a file name's extension (the sender's guess; the receiver may look at the content too).
    public init(fileName: String) {
        let ext = (fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "mp4", "mov", "m4v", "mkv", "avi", "webm", "hevc", "ts", "mts", "m2ts", "3gp", "wmv", "flv":
            self = .video
        case "gif": self = .gif
        case "jpg", "jpeg", "png", "heic", "heif", "webp", "tif", "tiff", "bmp", "dng", "avif":
            self = .image
        case "m4a", "mp3", "wav", "aif", "aiff", "aac", "flac", "caf", "ogg", "opus", "wma":
            self = .audio
        case "destinova": self = .project
        default: self = .other
        }
    }
}

/// Who a connection is for (the `role` of `Hello`).
public enum TransferConnectionRole: String, Codable, Sendable {
    /// Offers, answers, the end of a transfer, cancel.
    case control
    /// File chunks of one accepted transfer.
    case data
    /// Pairing two devices.
    case pair
}

/// The handshake payload each side sends (responder in message 2, initiator in message 3).
public struct TransferHello: Codable, Equatable, Sendable {
    /// The name people see ("Ann's iPad").
    public var name: String
    /// 32 hex digits: the first 16 bytes of SHA-256 of the static key (`TransferIdentity.deviceID`). Checked
    /// against the key the handshake proved.
    public var id: String
    /// "ios", "ipados", "windows", "macos", "android".
    public var platform: String
    /// The app's version, for display.
    public var app: String
    /// Initiator only: what the connection is for. The responder sends nil.
    public var role: TransferConnectionRole?
    /// Data connections only: the transfer they carry.
    public var transfer: String?
    /// Optional features, for later versions. None in version 1.
    public var features: [String]

    public init(name: String, id: String, platform: String, app: String, role: TransferConnectionRole? = nil,
                transfer: String? = nil, features: [String] = []) {
        self.name = name
        self.id = id
        self.platform = platform
        self.app = app
        self.role = role
        self.transfer = transfer
        self.features = features
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        id = try c.decode(String.self, forKey: .id)
        platform = try c.decodeIfPresent(String.self, forKey: .platform) ?? "unknown"
        app = try c.decodeIfPresent(String.self, forKey: .app) ?? ""
        role = try c.decodeIfPresent(TransferConnectionRole.self, forKey: .role)
        transfer = try c.decodeIfPresent(String.self, forKey: .transfer)
        features = try c.decodeIfPresent([String].self, forKey: .features) ?? []
    }
}

/// One file of an offer.
public struct TransferFileInfo: Codable, Equatable, Sendable {
    /// Its place in the offer, from 0. Chunks name files by it.
    public var i: Int
    /// The file name only (no folders); the receiver cleans it (`TransferNames.safeFileName`).
    public var name: String
    /// Bytes.
    public var size: Int64
    public var kind: TransferFileKind
    /// Last modified, milliseconds since 1970 UTC.
    public var modified: Int64

    public init(i: Int, name: String, size: Int64, kind: TransferFileKind, modified: Int64) {
        self.i = i
        self.name = name
        self.size = size
        self.kind = kind
        self.modified = modified
    }
}

public struct TransferOffer: Codable, Equatable, Sendable {
    /// A UUID, lowercase. The same id again (after a dropped connection) asks to resume.
    public var transfer: String
    public var files: [TransferFileInfo]
    /// Bytes per chunk: a power of two from 256 KiB to 64 MiB. 4 MiB normally.
    public var chunkSize: Int
    /// The most data connections the sender would open.
    public var streams: Int

    public init(transfer: String, files: [TransferFileInfo], chunkSize: Int = TransferPlan.defaultChunkSize,
                streams: Int = TransferPlan.defaultStreams) {
        self.transfer = transfer
        self.files = files
        self.chunkSize = chunkSize
        self.streams = streams
    }

    public var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }
}

/// The chunks the receiver already has of one file (when resuming).
public struct TransferHave: Codable, Equatable, Sendable {
    public var i: Int
    /// `ChunkBitmap.base64`.
    public var chunks: String

    public init(i: Int, chunks: String) {
        self.i = i
        self.chunks = chunks
    }
}

public struct TransferAccept: Codable, Equatable, Sendable {
    public var transfer: String
    /// Files with chunks already received; files not listed have none.
    public var have: [TransferHave]
    /// The most data connections the receiver takes. The sender opens min(its own, this).
    public var streams: Int

    public init(transfer: String, have: [TransferHave] = [], streams: Int = TransferPlan.defaultStreams) {
        self.transfer = transfer
        self.have = have
        self.streams = streams
    }
}

/// Why something was turned down or stopped.
public enum TransferReason: String, Codable, Sendable {
    /// The person said no (or cancelled).
    case declined
    /// Already receiving from someone else.
    case busy
    /// Not enough free space.
    case noSpace
    /// The offer breaks a rule (too many files, a bad chunk size, an unknown transfer).
    case invalid
    /// The other device isn't paired.
    case notPaired
    /// The sender's file changed or can't be read.
    case sourceChanged
    /// Anything else.
    case failed

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = TransferReason(rawValue: raw) ?? .failed
    }
}

public struct TransferReject: Codable, Equatable, Sendable {
    public var transfer: String
    public var reason: TransferReason

    public init(transfer: String, reason: TransferReason) {
        self.transfer = transfer
        self.reason = reason
    }
}

/// A chunk follows on this data connection: `length` bytes in data records, then `chunkEnd`.
public struct TransferChunk: Codable, Equatable, Sendable {
    public var f: Int
    public var c: Int
    public var offset: Int64
    public var length: Int

    public init(f: Int, c: Int, offset: Int64, length: Int) {
        self.f = f
        self.c = c
        self.offset = offset
        self.length = length
    }
}

public struct TransferChunkEnd: Codable, Equatable, Sendable {
    public var f: Int
    public var c: Int
    /// SHA-256 of the chunk's bytes, hex.
    public var sha256: String

    public init(f: Int, c: Int, sha256: String) {
        self.f = f
        self.c = c
        self.sha256 = sha256
    }
}

/// The receiver has the chunk on disk, checked (`ok`), or wants it again (`ok` false: its hash didn't match).
public struct TransferChunkAck: Codable, Equatable, Sendable {
    public var f: Int
    public var c: Int
    public var ok: Bool

    public init(f: Int, c: Int, ok: Bool = true) {
        self.f = f
        self.c = c
        self.ok = ok
    }
}

public struct TransferFileDigest: Codable, Equatable, Sendable {
    public var i: Int
    /// `TransferPlan.fileDigest`: SHA-256 of the file's chunk hashes in order, hex.
    public var sha256: String

    public init(i: Int, sha256: String) {
        self.i = i
        self.sha256 = sha256
    }
}

public struct TransferDone: Codable, Equatable, Sendable {
    public var transfer: String
    public var files: [TransferFileDigest]

    public init(transfer: String, files: [TransferFileDigest]) {
        self.transfer = transfer
        self.files = files
    }
}

public struct TransferID: Codable, Equatable, Sendable {
    public var transfer: String
    public init(transfer: String) { self.transfer = transfer }
}

public struct TransferCancel: Codable, Equatable, Sendable {
    public var transfer: String
    public var reason: TransferReason

    public init(transfer: String, reason: TransferReason = .declined) {
        self.transfer = transfer
        self.reason = reason
    }
}

public struct TransferFailure: Codable, Equatable, Sendable {
    public var reason: TransferReason
    public var message: String

    public init(reason: TransferReason, message: String) {
        self.reason = reason
        self.message = message
    }
}

/// A pairing value, hex (`pair.commit`: the commitment; `pair.nonce`, `pair.reveal`: a nonce; `pair.qr`: the proof).
public struct TransferPairValue: Codable, Equatable, Sendable {
    public var v: String
    public init(v: String) { self.v = v }
}

public struct TransferPairConfirm: Codable, Equatable, Sendable {
    public var ok: Bool
    public init(ok: Bool) { self.ok = ok }
}

/// Every control message.
public enum TransferMessage: Equatable, Sendable {
    case hello(TransferHello)
    case offer(TransferOffer)
    case accept(TransferAccept)
    case reject(TransferReject)
    case chunk(TransferChunk)
    case chunkEnd(TransferChunkEnd)
    case ack(TransferChunkAck)
    case done(TransferDone)
    case complete(TransferID)
    case cancel(TransferCancel)
    case error(TransferFailure)
    case ping
    case pong
    case pairCommit(TransferPairValue)
    case pairNonce(TransferPairValue)
    case pairReveal(TransferPairValue)
    case pairQR(TransferPairValue)
    case pairConfirm(TransferPairConfirm)
    /// A type this version doesn't know: ignored.
    case unknown(String)

    public var type: String {
        switch self {
        case .hello: return "hello"
        case .offer: return "offer"
        case .accept: return "accept"
        case .reject: return "reject"
        case .chunk: return "chunk"
        case .chunkEnd: return "chunkEnd"
        case .ack: return "ack"
        case .done: return "done"
        case .complete: return "complete"
        case .cancel: return "cancel"
        case .error: return "error"
        case .ping: return "ping"
        case .pong: return "pong"
        case .pairCommit: return "pair.commit"
        case .pairNonce: return "pair.nonce"
        case .pairReveal: return "pair.reveal"
        case .pairQR: return "pair.qr"
        case .pairConfirm: return "pair.confirm"
        case .unknown(let t): return t
        }
    }

    public enum CodingError: Error, Equatable {
        case notAnObject
        case missingType
        case tooLong
    }

    /// UTF-8 JSON with sorted keys (sorted only so the test vectors are stable; readers mustn't rely on order).
    public func encoded() throws -> [UInt8] {
        var object: [String: Any] = [:]
        func add<T: Encodable>(_ value: T) throws {
            let data = try JSONEncoder().encode(value)
            object = (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        }
        switch self {
        case .hello(let v): try add(v)
        case .offer(let v): try add(v)
        case .accept(let v): try add(v)
        case .reject(let v): try add(v)
        case .chunk(let v): try add(v)
        case .chunkEnd(let v): try add(v)
        case .ack(let v): try add(v)
        case .done(let v): try add(v)
        case .complete(let v): try add(v)
        case .cancel(let v): try add(v)
        case .error(let v): try add(v)
        case .pairCommit(let v), .pairNonce(let v), .pairReveal(let v), .pairQR(let v): try add(v)
        case .pairConfirm(let v): try add(v)
        case .ping, .pong, .unknown: break
        }
        object["t"] = type
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        guard data.count <= TransferWire.maxRecordBody else { throw CodingError.tooLong }
        return [UInt8](data)
    }

    public static func decode(_ bytes: [UInt8]) throws -> TransferMessage {
        guard bytes.count <= TransferWire.maxRecordBody else { throw CodingError.tooLong }
        let data = Data(bytes)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw CodingError.notAnObject }
        guard let type = object["t"] as? String else { throw CodingError.missingType }
        let decoder = JSONDecoder()
        func read<T: Decodable>(_: T.Type) throws -> T { try decoder.decode(T.self, from: data) }
        switch type {
        case "hello": return .hello(try read(TransferHello.self))
        case "offer": return .offer(try read(TransferOffer.self))
        case "accept": return .accept(try read(TransferAccept.self))
        case "reject": return .reject(try read(TransferReject.self))
        case "chunk": return .chunk(try read(TransferChunk.self))
        case "chunkEnd": return .chunkEnd(try read(TransferChunkEnd.self))
        case "ack": return .ack(try read(TransferChunkAck.self))
        case "done": return .done(try read(TransferDone.self))
        case "complete": return .complete(try read(TransferID.self))
        case "cancel": return .cancel(try read(TransferCancel.self))
        case "error": return .error(try read(TransferFailure.self))
        case "ping": return .ping
        case "pong": return .pong
        case "pair.commit": return .pairCommit(try read(TransferPairValue.self))
        case "pair.nonce": return .pairNonce(try read(TransferPairValue.self))
        case "pair.reveal": return .pairReveal(try read(TransferPairValue.self))
        case "pair.qr": return .pairQR(try read(TransferPairValue.self))
        case "pair.confirm": return .pairConfirm(try read(TransferPairConfirm.self))
        default: return .unknown(type)
        }
    }
}
