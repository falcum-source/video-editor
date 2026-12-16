import Combine
import EditorCore
import XCTest
@testable import Editor

final class PreviewPressureTests: XCTestCase {
    func testOnePurgeFansOutAndReopeningKeepsTheOriginalDeadline() {
        let source = PassthroughSubject<TimeInterval, Never>()
        var sharedPurges = 0
        let pressure = PreviewPressure(source.eraseToAnyPublisher()) { sharedPurges += 1 }
        var a = AdaptivePreviewPolicy()
        var b = AdaptivePreviewPolicy()
        var c = AdaptivePreviewPolicy()
        var first: AnyCancellable? = pressure.$latest.compactMap { $0 }.sink { a.memoryWarning(at: $0) }
        let second = pressure.$latest.compactMap { $0 }.sink { b.memoryWarning(at: $0) }
        source.send(100)
        XCTAssertEqual(sharedPurges, 1)
        XCTAssertEqual(a.level, 1)
        XCTAssertEqual(b.level, 1)
        first?.cancel()
        first = nil
        let reopened = pressure.$latest.compactMap { $0 }.sink { c.memoryWarning(at: $0) }
        XCTAssertEqual(sharedPurges, 1)
        XCTAssertEqual(c.memoryHeldUntil, 100 + a.settings.memoryHold)
        source.send(110)
        XCTAssertEqual(sharedPurges, 2)
        XCTAssertEqual(a.memoryHeldUntil, 100 + a.settings.memoryHold)
        XCTAssertEqual(c.memoryHeldUntil, b.memoryHeldUntil)
        XCTAssertFalse(c.tick(at: 110 + c.settings.memoryHold - 1))
        XCTAssertTrue(c.tick(at: 110 + c.settings.memoryHold))
        XCTAssertEqual(c.level, 0)
        withExtendedLifetime((second, reopened)) {}
    }
}
