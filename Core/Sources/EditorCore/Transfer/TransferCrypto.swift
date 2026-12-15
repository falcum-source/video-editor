import Foundation

// Nearby transfer (docs/transfer-protocol.md): the few cryptographic primitives the protocol needs, behind a small
// protocol. The core is Foundation only and CryptoKit isn't on Linux, so the app supplies the real implementation
// (App/Sources/Engine/Transfer/CryptoKitTransferCrypto.swift) and the core's tests use a slow plain-Swift one whose
// output is checked against the RFC vectors and an independent Noise implementation.

/// The cipher suite of protocol version 1: X25519, ChaCha20-Poly1305 (IETF, 96-bit nonce), SHA-256.
public protocol TransferCrypto {
    /// 32 random bytes from a secure generator: an X25519 private key.
    func randomPrivateKey() -> [UInt8]
    /// Fills `count` bytes from a secure generator (pairing nonces, QR secrets).
    func randomBytes(_ count: Int) -> [UInt8]
    /// The X25519 public key of a private key.
    func publicKey(of privateKey: [UInt8]) throws -> [UInt8]
    /// X25519(privateKey, publicKey): 32 bytes. Throws for a low-order public key (an all-zero result).
    func dh(privateKey: [UInt8], publicKey: [UInt8]) throws -> [UInt8]
    /// ChaCha20-Poly1305 seal: ciphertext followed by the 16-byte tag. `nonce` is the Noise nonce: the 96-bit IETF
    /// nonce is four zero bytes then `nonce` little-endian.
    func seal(key: [UInt8], nonce: UInt64, associatedData: [UInt8], plaintext: [UInt8]) throws -> [UInt8]
    /// The opposite of `seal`; throws `TransferCryptoError.authenticationFailed` when the tag doesn't match.
    func open(key: [UInt8], nonce: UInt64, associatedData: [UInt8], ciphertext: [UInt8]) throws -> [UInt8]
    /// SHA-256.
    func sha256(_ data: [UInt8]) -> [UInt8]
    /// HMAC-SHA256. A default is given in terms of `sha256`.
    func hmacSHA256(key: [UInt8], data: [UInt8]) -> [UInt8]
}

public enum TransferCryptoError: Error, Equatable {
    case badKeyLength
    case lowOrderPoint
    case authenticationFailed
    case nonceExhausted
}

extension TransferCrypto {
    public func hmacSHA256(key: [UInt8], data: [UInt8]) -> [UInt8] {
        TransferHashing.hmac(key: key, data: data, hash: sha256)
    }

    /// Noise's HKDF (HMAC-SHA256, output split in 32-byte parts), two or three outputs.
    public func hkdf(chainingKey: [UInt8], inputKeyMaterial: [UInt8], outputs: Int) -> [[UInt8]] {
        let temp = hmacSHA256(key: chainingKey, data: inputKeyMaterial)
        var result: [[UInt8]] = []
        var previous: [UInt8] = []
        for index in 1...outputs {
            previous = hmacSHA256(key: temp, data: previous + [UInt8(index)])
            result.append(previous)
        }
        return result
    }
}

/// SHA-256 and HMAC without any crypto library, for the core's own use (file names, tests) and as the default of
/// `TransferCrypto.hmacSHA256`. Slow next to CryptoKit: the app hashes file chunks with CryptoKit.
public enum TransferHashing {
    public static func sha256(_ data: [UInt8]) -> [UInt8] { SHA256Digest.hash(data) }

    public static func hmac(key: [UInt8], data: [UInt8], hash: ([UInt8]) -> [UInt8] = sha256) -> [UInt8] {
        var block = key.count > 64 ? hash(key) : key
        block += [UInt8](repeating: 0, count: 64 - block.count)
        let inner = hash(block.map { $0 ^ 0x36 } + data)
        return hash(block.map { $0 ^ 0x5c } + inner)
    }
}

// MARK: Hex and base64url

public enum TransferEncoding {
    public static func hex(_ bytes: [UInt8]) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(bytes.count * 2)
        for b in bytes {
            out.append(digits[Int(b >> 4)])
            out.append(digits[Int(b & 15)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Lower- or upper-case hex; nil for an odd length or another character.
    public static func bytes(hex: String) -> [UInt8]? {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        func value(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 97...102: return c - 87
            case 65...70: return c - 55
            default: return nil
            }
        }
        var out = [UInt8]()
        out.reserveCapacity(chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = value(chars[i]), let lo = value(chars[i + 1]) else { return nil }
            out.append(hi << 4 | lo)
            i += 2
        }
        return out
    }

    /// RFC 4648 base64url without padding (QR payloads).
    public static func base64url(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func bytes(base64url text: String) -> [UInt8]? {
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard !s.contains("=") else { return nil }
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s).map { [UInt8]($0) }
    }
}
