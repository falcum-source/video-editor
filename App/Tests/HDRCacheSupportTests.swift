import EditorCore
import XCTest
@testable import Editor

final class HDRCacheSupportTests: XCTestCase {
    func testMain10RejectionStopsTheWholeMatchingQueueUntilExplicitRetry() throws {
        let settings = RenderCacheSettings(width: 1920, height: 1080)
        let format = try XCTUnwrap(HDRCacheFormat(settings: settings, frameRate: .fps60, range: .hlg))
        var support = HDRCacheSupport()
        var probes = 0
        for _ in 0..<360 {
            let answer = support.check(format) { actual in
                XCTAssertEqual(actual, format)
                probes += 1
                return false
            }
            support.record(answer, for: format)
            XCTAssertEqual(support.answer(for: format), false)
        }
        XCTAssertEqual(probes, 1)
        XCTAssertNil(support.answer(for: HDRCacheFormat(settings: settings, frameRate: .fps60, range: .pq)))
        XCTAssertNil(support.answer(for: HDRCacheFormat(settings: settings, frameRate: .ntsc30, range: .hlg)))
        let smaller = RenderCacheSettings(width: 960, height: 540)
        XCTAssertNil(support.answer(for: HDRCacheFormat(settings: smaller, frameRate: .fps60, range: .hlg)))
        let sdr = HDRCacheFormat(settings: settings, frameRate: .fps60, range: .sdr)
        XCTAssertNil(sdr)
        XCTAssertNil(support.check(sdr) { _ in XCTFail("SDR never probes Main10"); return false })
        support.retry()
        XCTAssertNil(support.answer(for: format))
        let available = support.check(format) { _ in true }
        support.record(available, for: format)
        XCTAssertEqual(support.check(format) { _ in XCTFail("Repeating a successful probe"); return nil }, true)
    }

    func testTemporaryProbeFailureLeavesAnotherAttemptAvailable() throws {
        let format = try XCTUnwrap(HDRCacheFormat(settings: .init(width: 640, height: 360),
                                                  frameRate: .fps30, range: .pq))
        var support = HDRCacheSupport()
        let unknown = support.check(format) { _ in nil }
        support.record(unknown, for: format)
        XCTAssertNil(support.answer(for: format))
        XCTAssertEqual(support.check(format) { _ in true }, true)
    }
}
