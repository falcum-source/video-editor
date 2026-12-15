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
}
