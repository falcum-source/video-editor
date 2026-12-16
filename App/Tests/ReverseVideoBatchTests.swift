import EditorCore
import XCTest
@testable import Editor

final class ReverseVideoBatchTests: XCTestCase {
    private final class Meter {
        var live = 0
        var peak = 0
    }

    /// Count live references, including the new sample before append evicts
    /// the oldest one. No 4K buffers need to be allocated by this test.
    private final class Picture {
        let at: Time
        let bytes: Int
        let meter: Meter
        init(_ at: Time, bytes: Int, meter: Meter) {
            self.at = at
            self.bytes = bytes
            self.meter = meter
            meter.live += bytes
            meter.peak = max(meter.peak, meter.live)
        }
        deinit { meter.live -= bytes }
    }

    func testHighRateBurstKeepsVFRIntervalsAndBoundsPaddedPictures() throws {
        let step = FrameRate(120000, 1001).frame
        let first = Time(seconds: 0.25)
        var points = [first]
        for i in 0..<599 {
            let interval = i % 45 == 0 ? step.scaled(by: 4) : step.scaled(by: i % 3 == 0 ? 0.5 : 1)
            points.append(try XCTUnwrap(points.last) + interval)
        }
        let last = try XCTUnwrap(points.last) + step
        let length = last + Time(seconds: 0.15)
        typealias Batch = ReverseVideoBatch<Picture>
        for hdr in [false, true] {
            let cost = (hdr ? 8192 : 4096) * 2176 * 3 / 2
            XCTAssertGreaterThan(24 * cost, Batch.budget, "The old 0.2 second floor overflowed even before VFR")
            let meter = Meter()
            let window = Batch.window(width: 3840, height: 2160, fps: 120, tenBit: hdr)
            var after = last, end = last, next = points.count - 1
            while end > first {
                let start = max(first, end - window)
                var batch = Batch()
                for pts in points where pts >= start && pts < end {
                    let picture = Picture(pts, bytes: cost, meter: meter)
                    XCTAssertTrue(batch.append(picture, time: pts, cost: cost))
                    XCTAssertLessThanOrEqual(batch.bytes + cost, Batch.budget)
                }
                let resume = batch.resume(before: start)
                guard resume < end else { return XCTFail("Reader made no progress") }
                while let frame = batch.pop(length: length, after: &after) {
                    guard next >= 0 else { return XCTFail("Frame appeared twice") }
                    XCTAssertEqual(frame.picture.at, points[next])
                    let following = next == points.count - 1 ? last : points[next + 1]
                    XCTAssertEqual(frame.presentation, length - following)
                    next -= 1
                }
                end = resume
            }
            XCTAssertEqual(next, -1)
            XCTAssertEqual(after, first)
            XCTAssertLessThanOrEqual(meter.peak, Batch.budget)
            XCTAssertEqual(meter.peak, Batch.budget / cost * cost)
            XCTAssertEqual(meter.live, 0)
        }
    }

    func testBoundedTailWithOutOfOrderSamplesAndDuplicateTime() {
        var batch = ReverseVideoBatch<Int>(limit: 40)
        XCTAssertFalse(batch.append(5, time: .zero, cost: 21))
        for i in [2, 3, 1, 4, 4] {
            XCTAssertTrue(batch.append(i, time: Time(flicks: Int64(i)), cost: 10))
        }
        XCTAssertEqual(batch.resume(before: .zero), Time(flicks: 3))
        var after = Time(flicks: 5)
        let length = after
        XCTAssertEqual(batch.pop(length: length, after: &after)?.picture, 4)
        XCTAssertEqual(batch.pop(length: length, after: &after)?.picture, 3)
        XCTAssertNil(batch.pop(length: length, after: &after))
    }
}
