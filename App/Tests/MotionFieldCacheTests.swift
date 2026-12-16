import EditorCore
import Foundation
import XCTest
@testable import Editor

final class MotionFieldCacheTests: XCTestCase {
    private typealias Cache = MotionFieldCache<Int, Int>

    func testReplayAndPausedEditsOnlyPrepareMissingSamples() {
        let clip = UUID(), load = UUID()
        for fps: Int64 in [60, 120] {
            let frame = FrameRate(fps).frame
            let cache = Cache()
            var reads = 0, measurements = 0
            func shot(_ index: Int64) -> Cache.Shot {
                Cache.Shot(clipID: clip, loadID: load, orientation: 1, sourceTime: Time(flicks: index * frame.flicks),
                           stabilization: nil, width: 960, height: 540)
            }
            func draw(_ index: Int64) {
                let result = cache.field(before: shot(index), now: shot(index + 1), quality: 2) { shot, previous in
                    reads += 1
                    let actual = shot.sourceTime.flicks / frame.flicks
                    XCTAssertEqual(actual, previous ? index : index + 1)
                    return Int(actual)
                } measure: { now, before in
                    measurements += 1
                    return now - before
                }
                XCTAssertEqual(result, 1)
            }
            for index in 0..<(fps * 10) { draw(index) }
            XCTAssertEqual(reads, Int(fps) * 10 + 1)
            XCTAssertEqual(measurements, Int(fps) * 10)
            for _ in 0..<100 { draw(fps * 10 - 1) }
            XCTAssertEqual(reads, Int(fps) * 10 + 1)
            XCTAssertEqual(measurements, Int(fps) * 10)
            draw(0) // The oldest copies and field were evicted.
            XCTAssertEqual(reads, Int(fps) * 10 + 3)
        }
    }

    func testSourceOrientationAndStabilizationSeparateBothFramesAndFields() {
        let cache = Cache(), clip = UUID(), first = UUID(), second = UUID()
        var reads = 0
        func draw(_ id: UUID, turn: UInt32 = 1, stabilize: Stabilization? = nil, quality: Int = 2) -> Int? {
            func shot(_ time: Time) -> Cache.Shot {
                Cache.Shot(clipID: clip, loadID: id, orientation: turn, sourceTime: time,
                           stabilization: stabilize, width: 64, height: 64)
            }
            return cache.field(before: shot(.zero), now: shot(FrameRate.fps60.frame), quality: quality) { _, _ in
                reads += 1
                return reads
            } measure: { now, _ in now + quality }
        }
        XCTAssertEqual(draw(first), 4)
        XCTAssertEqual(draw(first, quality: 3), 5)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(draw(second), 6)
        XCTAssertEqual(draw(second, turn: 6), 8)
        let settings = Stabilization(analysisID: UUID(), clipID: clip,
                                     sourceRange: TimeRange(start: .zero, duration: FrameRate.fps60.frame))
        XCTAssertEqual(draw(second, turn: 6, stabilize: settings), 10)
        XCTAssertEqual(reads, 8)
    }
}
