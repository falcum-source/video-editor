import Foundation
import CryptoKit
import EditorCore

struct CryptoKitTransferCrypto: TransferCrypto {
    private typealias Key = Curve25519.KeyAgreement.PrivateKey
    func randomPrivateKey() -> [UInt8] { Array(Key().rawRepresentation) }
    func randomBytes(_ count: Int) -> [UInt8] { (0..<count).map { _ in UInt8.random(in: .min ... .max) } }
    func publicKey(of privateKey: [UInt8]) throws -> [UInt8] {
        Array(try Key(rawRepresentation: privateKey).publicKey.rawRepresentation)
    }
    func dh(privateKey: [UInt8], publicKey: [UInt8]) throws -> [UInt8] {
        let key = try Key(rawRepresentation: privateKey)
        let shared = try key.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: publicKey))
        let bytes = shared.withUnsafeBytes { Array($0) }
        guard bytes.contains(where: { $0 != 0 }) else { throw TransferCryptoError.lowOrderPoint }
        return bytes
    }
    func sha256(_ data: [UInt8]) -> [UInt8] { Array(SHA256.hash(data: Data(data))) }

    private func iv(_ nonce: UInt64) -> Data {
        Data(repeating: 0, count: 4) + withUnsafeBytes(of: nonce.littleEndian) { Data($0) }
    }

    func seal(key: [UInt8], nonce: UInt64, associatedData: [UInt8], plaintext: [UInt8]) throws -> [UInt8] {
        let box = try ChaChaPoly.seal(Data(plaintext), using: SymmetricKey(data: Data(key)),
                                      nonce: .init(data: iv(nonce)), authenticating: Data(associatedData))
        return Array(box.combined.dropFirst(12))
    }

    func open(key: [UInt8], nonce: UInt64, associatedData: [UInt8], ciphertext: [UInt8]) throws -> [UInt8] {
        do {
            let box = try ChaChaPoly.SealedBox(combined: iv(nonce) + Data(ciphertext))
            return Array(try ChaChaPoly.open(box, using: SymmetricKey(data: Data(key)),
                                             authenticating: Data(associatedData)))
        } catch { throw TransferCryptoError.authenticationFailed }
    }
}
