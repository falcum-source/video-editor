import EditorCore
import XCTest
@testable import Editor

final class NearbyCryptoTests: XCTestCase {
    func testHandshakeAndAuthenticatedTransport() throws {
        let crypto = CryptoKitTransferCrypto()
        var a = try NoiseHandshake(role: .initiator, crypto: crypto,
                                   staticPrivateKey: crypto.randomPrivateKey(), prologue: TransferWire.preamble())
        var b = try NoiseHandshake(role: .responder, crypto: crypto,
                                   staticPrivateKey: crypto.randomPrivateKey(), prologue: TransferWire.preamble())
        XCTAssertEqual(try b.readMessage(a.writeMessage()), [])
        XCTAssertEqual(try a.readMessage(b.writeMessage(payload: [1])), [1])
        XCTAssertEqual(try b.readMessage(a.writeMessage(payload: [2])), [2])
        XCTAssertEqual(a.handshakeHash, b.handshakeHash)
        var sender = SecureChannel(crypto: crypto, keys: try a.split())
        var receiver = SecureChannel(crypto: crypto, keys: try b.split())
        let frame = Array(try sender.seal(.ping).dropFirst(4))
        var corrupt = frame
        corrupt[0] ^= 1
        XCTAssertThrowsError(try receiver.open(corrupt))
        XCTAssertEqual(try receiver.open(frame), .control(.ping))
        XCTAssertThrowsError(try receiver.open(frame))
    }

    // Independent X25519, HMAC and ChaChaPoly calculation using Python cryptography.
    func testInteroperabilityVector() throws {
        let crypto = CryptoKitTransferCrypto()
        func key(_ byte: UInt8) -> [UInt8] { Array(repeating: byte, count: 32) }
        var a = try NoiseHandshake(role: .initiator, crypto: crypto, staticPrivateKey: key(1),
                                   prologue: TransferWire.preamble(), fixedEphemeral: key(3))
        _ = try a.writeMessage()
        let response = try XCTUnwrap(TransferEncoding.bytes(hex:
            "ac01b2209e86354fb853237b5de0f4fab13c7fcbf433a61c019369617fecf10b85e987f334561c4942a61ab2cce4d217" +
            "6528515ce90a44cc982d339ea809855232a4e7b391b195e3a8f7aa5696404efd1bb5a05b0ca2eeca625cfe4fe46186cd51"))
        XCTAssertEqual(try a.readMessage(response), [1])
        XCTAssertEqual(TransferEncoding.hex(try a.writeMessage(payload: [2])),
                       "c3e615be84281bf0e2732370ffa2becd8110548e0d540bb01de64834d81268f361a4bdf7420520c0867261431f8f9956bb9c45724edce0bd73a344d2605697b3d8")
        let keys = try a.split()
        XCTAssertEqual(TransferEncoding.hex(keys.handshakeHash),
                       "199523f18aa3153befe91f2bf93e6ba1d65fc7dbd301b8e72828e06cb750a71f")
        XCTAssertEqual(TransferEncoding.hex(keys.send),
                       "57dd3802ffbaa50ec09f2273e24e7676b6bfaea55cb2b6790ebf213b185350c1")
        XCTAssertEqual(TransferEncoding.hex(keys.receive),
                       "b5b137a6f2200c7d458fbe6b9b7472d7104c1ea67d80118b3111fdf522286807")
        XCTAssertThrowsError(try crypto.dh(privateKey: key(1), publicKey: key(0)))
    }
}
