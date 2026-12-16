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

    // Independent Python cryptography vectors continuing the handshake above.
    // Counter one distinguishes the Noise nonce from a 96-bit little-endian integer.
    func testTransportPairingVectorsAndLeadingZero() throws {
        let crypto = CryptoKitTransferCrypto()
        let hash = try XCTUnwrap(TransferEncoding.bytes(hex:
            "199523f18aa3153befe91f2bf93e6ba1d65fc7dbd301b8e72828e06cb750a71f"))
        let a = try XCTUnwrap(TransferEncoding.bytes(hex:
            "57dd3802ffbaa50ec09f2273e24e7676b6bfaea55cb2b6790ebf213b185350c1"))
        let b = try XCTUnwrap(TransferEncoding.bytes(hex:
            "b5b137a6f2200c7d458fbe6b9b7472d7104c1ea67d80118b3111fdf522286807"))
        var sender = SecureChannel(crypto: crypto, keys: .init(send: a, receive: b, handshakeHash: hash))
        var receiver = SecureChannel(crypto: crypto, keys: .init(send: b, receive: a, handshakeHash: hash))
        let s = [UInt8](repeating: 0x05, count: 32)
        let r = [UInt8](repeating: 0x1c, count: 32)
        let commitment = TransferEncoding.hex(crypto.sha256(hash + s))
        XCTAssertEqual(try TransferPlan.code(hash: hash, sender: s, receiver: r), "077509")

        func check(_ message: TransferMessage, from tx: inout SecureChannel, to rx: inout SecureChannel,
                   frame: String) throws {
            XCTAssertEqual(TransferEncoding.hex(try tx.seal(message)), frame)
            var reader = FrameReader()
            reader.append(try XCTUnwrap(TransferEncoding.bytes(hex: frame)))
            let payload = try XCTUnwrap(reader.next())
            XCTAssertEqual(reader.buffered, 0)
            XCTAssertEqual(try rx.open(payload), .control(message))
        }
        try check(.pairCommit(.init(v: commitment)), from: &sender, to: &receiver, frame:
            "0000006b2effe80277a5b405fac8113d7d70268c3af300ce16125e2e4e17632506440c32eb4570650c89505e8267f6" +
            "6077444b5b3fab280024ff459f4c4904b490e475aa744e96e1ae2673036d074d90bf73e940caf105d2cf816bbefa66" +
            "86298a976eb7a509ef2341a5df17a60526")
        try check(.pairNonce(.init(v: TransferEncoding.hex(r))), from: &receiver, to: &sender, frame:
            "0000006aa49b1709125b96c040ba6b401fa202107fc11e12ac78af9aae0770c46c3d1dcd6b9d980cef144ae054508e" +
            "a9b4d1ff245380d6db6457f304f00cd3836490bb92136e6e4a77536ae2288ac48fb2e5c67cc663aba73c6d54fd3969" +
            "0c18117ba525a985c4e67ae84c7bbd56")
        try check(.pairReveal(.init(v: TransferEncoding.hex(s))), from: &sender, to: &receiver, frame:
            "0000006b29b995331b329292bdc8154029ee419064b2e32cc0fdc380786efaf9dc889a24068313540253862352c802" +
            "cbfaa2b8ea71f83e63136667d61d014f3636a8bf300ce9374606bdb5cdab8bee8b9990219a169cb4f2203686ece5dd" +
            "4f2228fc6743e56d06095c16dfb4a04c82")
        try check(.pairConfirm(.init(ok: true)), from: &receiver, to: &sender, frame:
            "0000002fd25400c51734cecfacc23ecd529b45949f47efa6f24d5c7fcd5ce07400f8451c6a11c3c6a0ebd24677bd58" +
            "95a7849a")
        try check(.pairConfirm(.init(ok: true)), from: &sender, to: &receiver, frame:
            "0000002fe340a1482f4fbdd63516bbfa534016e1caadc373dea91d7b8a0a56217c726b86445efd466452f1c3682a72" +
            "117e1776")
    }
}
