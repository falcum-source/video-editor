import Foundation

// The handshake every transfer connection starts with: Noise_XX_25519_ChaChaPoly_SHA256 (noiseprotocol.org, rev 34),
// exactly as specified, so the Windows app can use any Noise library (the `snow` crate) or a few lines of its own.
// XX: both sides send their long-term (static) key, encrypted, and prove they hold it; nothing about them is in the
// clear but a fresh ephemeral key. Whether a static key is trusted (paired) is decided after the handshake.

/// One direction's key and counter. Records are numbered from 0; the counter is the Noise nonce.
public struct NoiseCipherState {
    public private(set) var key: [UInt8]?
    public private(set) var nonce: UInt64 = 0

    public init(key: [UInt8]? = nil) { self.key = key }

    mutating func initializeKey(_ key: [UInt8]) {
        self.key = key
        nonce = 0
    }

    public mutating func encrypt(_ crypto: TransferCrypto, associatedData: [UInt8], plaintext: [UInt8]) throws -> [UInt8] {
        guard let key else { return plaintext }
        guard nonce != .max else { throw TransferCryptoError.nonceExhausted }
        let out = try crypto.seal(key: key, nonce: nonce, associatedData: associatedData, plaintext: plaintext)
        nonce += 1
        return out
    }

    public mutating func decrypt(_ crypto: TransferCrypto, associatedData: [UInt8], ciphertext: [UInt8]) throws -> [UInt8] {
        guard let key else { return ciphertext }
        guard nonce != .max else { throw TransferCryptoError.nonceExhausted }
        let out = try crypto.open(key: key, nonce: nonce, associatedData: associatedData, ciphertext: ciphertext)
        nonce += 1
        return out
    }
}

public enum NoiseError: Error, Equatable {
    case wrongTurn
    case messageTooShort
    case messageTooLong
    case handshakeNotComplete
}

/// The two keys a finished handshake gives, from this side's point of view.
public struct NoiseTransportKeys: Equatable {
    /// Encrypts what this side sends.
    public let send: [UInt8]
    /// Decrypts what this side receives.
    public let receive: [UInt8]
    /// The handshake hash: the same on both sides, unique to this connection. Pairing codes are derived from it.
    public let handshakeHash: [UInt8]

    public init(send: [UInt8], receive: [UInt8], handshakeHash: [UInt8]) {
        self.send = send
        self.receive = receive
        self.handshakeHash = handshakeHash
    }
}

/// Noise_XX_25519_ChaChaPoly_SHA256. Three messages: initiator `-> e`, responder `<- e, ee, s, es`, initiator
/// `-> s, se`. Each may carry a payload (version 1 puts the `Hello` in the second and third, docs/handover/windows-transfer.md).
public struct NoiseHandshake {
    public enum Role: Equatable { case initiator, responder }

    public static let protocolName = "Noise_XX_25519_ChaChaPoly_SHA256"
    /// Noise's own limit on one handshake or transport message.
    public static let maxMessageLength = 65_535

    public let role: Role
    private let crypto: TransferCrypto
    private let staticPrivate: [UInt8]
    private let staticPublic: [UInt8]
    private var ephemeralPrivate: [UInt8]?
    private var remoteEphemeral: [UInt8]?
    public private(set) var remoteStaticKey: [UInt8]?
    private var chainingKey: [UInt8]
    public private(set) var handshakeHash: [UInt8]
    private var cipher = NoiseCipherState()
    /// Which of the three messages comes next (3: done).
    public private(set) var step = 0
    private let fixedEphemeral: [UInt8]?

    /// `fixedEphemeral` is only for test vectors; leave it nil so a fresh one is made.
    public init(role: Role, crypto: TransferCrypto, staticPrivateKey: [UInt8], prologue: [UInt8],
                fixedEphemeral: [UInt8]? = nil) throws {
        guard staticPrivateKey.count == 32 else { throw TransferCryptoError.badKeyLength }
        self.role = role
        self.crypto = crypto
        staticPrivate = staticPrivateKey
        staticPublic = try crypto.publicKey(of: staticPrivateKey)
        self.fixedEphemeral = fixedEphemeral
        var name = Array(Self.protocolName.utf8)
        // Exactly 32 bytes, so it is used as is (shorter would be padded with zeros, longer hashed).
        if name.count < 32 { name += [UInt8](repeating: 0, count: 32 - name.count) }
        handshakeHash = name.count == 32 ? name : crypto.sha256(name)
        chainingKey = handshakeHash
        mixHash(prologue)
    }

    public var isComplete: Bool { step == 3 }
    /// Whether this side writes the next message.
    public var isMyTurn: Bool { (step % 2 == 0) == (role == .initiator) }

    // MARK: Messages

    public mutating func writeMessage(payload: [UInt8] = []) throws -> [UInt8] {
        guard !isComplete, isMyTurn else { throw NoiseError.wrongTurn }
        var out: [UInt8] = []
        switch step {
        case 0:
            try writeEphemeral(into: &out)
        case 1:
            try writeEphemeral(into: &out)
            try mixKey(crypto.dh(privateKey: ephemeralPrivate!, publicKey: remoteEphemeral!))  // ee
            out += try encryptAndHash(staticPublic)                                            // s
            try mixKey(crypto.dh(privateKey: staticPrivate, publicKey: remoteEphemeral!))      // es
        default:
            out += try encryptAndHash(staticPublic)                                            // s
            try mixKey(crypto.dh(privateKey: staticPrivate, publicKey: remoteEphemeral!))      // se
        }
        out += try encryptAndHash(payload)
        guard out.count <= Self.maxMessageLength else { throw NoiseError.messageTooLong }
        step += 1
        return out
    }

    /// Reads the other side's message; returns its payload.
    public mutating func readMessage(_ message: [UInt8]) throws -> [UInt8] {
        guard !isComplete, !isMyTurn else { throw NoiseError.wrongTurn }
        guard message.count <= Self.maxMessageLength else { throw NoiseError.messageTooLong }
        var rest = ArraySlice(message)
        func take(_ n: Int) throws -> [UInt8] {
            guard rest.count >= n else { throw NoiseError.messageTooShort }
            defer { rest = rest.dropFirst(n) }
            return Array(rest.prefix(n))
        }
        let hasKeyAfterwards: Bool
        switch step {
        case 0:
            remoteEphemeral = try take(32)
            mixHash(remoteEphemeral!)
            hasKeyAfterwards = false
        case 1:
            remoteEphemeral = try take(32)
            mixHash(remoteEphemeral!)
            try mixKey(crypto.dh(privateKey: ephemeralPrivate!, publicKey: remoteEphemeral!))  // ee
            remoteStaticKey = try decryptAndHash(take(48))                                     // s
            try mixKey(crypto.dh(privateKey: ephemeralPrivate!, publicKey: remoteStaticKey!))  // es
            hasKeyAfterwards = true
        default:
            remoteStaticKey = try decryptAndHash(take(48))                                     // s
            try mixKey(crypto.dh(privateKey: ephemeralPrivate!, publicKey: remoteStaticKey!))  // se
            hasKeyAfterwards = true
        }
        if hasKeyAfterwards, rest.count < 16 { throw NoiseError.messageTooShort }
        let payload = try decryptAndHash(Array(rest))
        step += 1
        return payload
    }

    /// The transport keys, once all three messages are through.
    public func split() throws -> NoiseTransportKeys {
        guard isComplete else { throw NoiseError.handshakeNotComplete }
        let keys = crypto.hkdf(chainingKey: chainingKey, inputKeyMaterial: [], outputs: 2)
        // Noise: the first key encrypts initiator-to-responder.
        return role == .initiator
            ? NoiseTransportKeys(send: keys[0], receive: keys[1], handshakeHash: handshakeHash)
            : NoiseTransportKeys(send: keys[1], receive: keys[0], handshakeHash: handshakeHash)
    }

    // MARK: Symmetric state

    private mutating func writeEphemeral(into out: inout [UInt8]) throws {
        let key = fixedEphemeral ?? crypto.randomPrivateKey()
        ephemeralPrivate = key
        let pub = try crypto.publicKey(of: key)
        out += pub
        mixHash(pub)
    }

    private mutating func mixHash(_ data: [UInt8]) {
        handshakeHash = crypto.sha256(handshakeHash + data)
    }

    private mutating func mixKey(_ input: [UInt8]) {
        let out = crypto.hkdf(chainingKey: chainingKey, inputKeyMaterial: input, outputs: 2)
        chainingKey = out[0]
        cipher.initializeKey(out[1])
    }

    private mutating func encryptAndHash(_ plaintext: [UInt8]) throws -> [UInt8] {
        let out = try cipher.encrypt(crypto, associatedData: handshakeHash, plaintext: plaintext)
        mixHash(out)
        return out
    }

    private mutating func decryptAndHash(_ ciphertext: [UInt8]) throws -> [UInt8] {
        let out = try cipher.decrypt(crypto, associatedData: handshakeHash, ciphertext: ciphertext)
        mixHash(ciphertext)
        return out
    }
}
