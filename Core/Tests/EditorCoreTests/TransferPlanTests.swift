import XCTest
import EditorCore

final class TransferPlanTests: XCTestCase {
    let id = "e16a6b60-7756-49fa-a578-508292861a38"
    func offer(_ size: Int64) -> TransferOffer {
        .init(transfer: id, files: [.init(i: 0, name: "test.mov", size: size, kind: .video, modified: 0)])
    }

    func testBoundsAndResume() throws {
        let plan = try TransferPlan(offer(8 * 4194304 + 19))
        XCTAssertEqual(try plan.chunk(8), .init(f: 0, c: 8, offset: 33554432, length: 19))
        XCTAssertThrowsError(try plan.chunk(9))
        XCTAssertEqual(try plan.prefix(9).first?.chunks, "/wE=")
        for n in 0...9 { XCTAssertEqual(try plan.resume(plan.prefix(n)), n) }
        XCTAssertThrowsError(try plan.resume([.init(i: 0, chunks: "AgA=")]))
        XCTAssertEqual(try TransferPlan(offer(0)).count, 0)
        XCTAssertThrowsError(try TransferPlan(offer(-1)))
        XCTAssertThrowsError(try TransferPlan(offer(.max)))
        for name in ["", "..", "a/b", "a\\b", "a\u{202e}exe", "c:bad"] {
            var bad = offer(1)
            bad.files[0].name = name
            XCTAssertThrowsError(try TransferPlan(bad))
        }
    }

    func testControlAndFraming() throws {
        let message = TransferMessage.offer(offer(1024))
        let bytes = TransferWire.frame(try message.encoded())
        var reader = FrameReader()
        for b in bytes.dropLast() {
            reader.append([b])
            XCTAssertNil(try reader.next())
        }
        reader.append([bytes.last!] + bytes)
        for _ in 0..<2 { XCTAssertEqual(try TransferMessage.decode(XCTUnwrap(reader.next())), message) }
        reader.append([0, 1, 0, 0])
        XCTAssertThrowsError(try reader.next())
        XCTAssertThrowsError(try TransferWire.readPreamble(TransferWire.preamble(version: 2)))
    }

    func testCodeVector() throws {
        let zero = [UInt8](repeating: 0, count: 32)
        XCTAssertEqual(try TransferPlan.code(hash: zero, sender: zero, receiver: zero), "871441")
        XCTAssertThrowsError(try TransferPlan.code(hash: [], sender: zero, receiver: zero))
    }
}
