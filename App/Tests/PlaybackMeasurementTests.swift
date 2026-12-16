import EditorCore
import XCTest
@testable import Editor

/// Synthetic compositor requests and a monotonic display clock. No timers, decoder or device required.
final class PlaybackMeasurementTests: XCTestCase {
    func testReorderedRequestsAtBothRefreshRatesDoNotLowerAutomaticQuality() throws {
        for hz in [60, 120] {
            for omitFrames in [false, true] {
                let meter = PlaybackMeter(), counter = RenderStats(now: 0)
                var policy = AdaptivePreviewPolicy()
                policy.playbackStarted(at: 0)
                let frame = FrameRate.fps30.frame
                var lookups = 0
                func source() -> RenderStats { lookups += 1; return counter }
                for tick in 0...(5 * hz) {
                    let now = Double(tick) / Double(hz)
                    if let stats = meter.sample(at: now, from: source()) {
                        let second = tick / hz
                        XCTAssertEqual(stats.framesPerSecond, omitFrames ? 28 : 30, accuracy: 0.001)
                        XCTAssertEqual(stats.droppedFrames, omitFrames ? 2 * second : 0)
                        let sample = PlaybackSample(framesPerSecond: stats.framesPerSecond, targetFramesPerSecond: 30,
                                                    averageRenderMilliseconds: stats.averageRenderMilliseconds,
                                                    slowestRenderMilliseconds: stats.slowestRenderMilliseconds,
                                                    droppedFrames: stats.droppedFrames, framesDrawn: stats.framesDrawn)
                        policy.observe(sample, at: now)
                    }
                    guard tick % (hz / 30) == 0, tick < 5 * hz else { continue }
                    let index = tick / (hz / 30)
                    let local = index % 30
                    if omitFrames && (local == 8 || local == 9) { continue }
                    let offset = local == 1 ? 1 : (local == 2 ? -1 : 0)
                    let t = frame.scaled(by: Double(index + offset))
                    counter.asked(t, frame: frame, began: now)
                    counter.drew(t, seconds: 0.004, began: now)
                }
                XCTAssertEqual(lookups, 6)
                XCTAssertEqual(policy.level, omitFrames ? 2 : 0)
            }
        }
    }

    func testLateRequestOnlyFillsItsOwnGapOnceAndCannotRewindPublishedDrops() {
        let counter = RenderStats(now: 0)
        counter.setPlaying(true, now: 0)
        let frame = FrameRate.ntsc60.frame
        for n in [0, 5, 3, 3, 4, 2, 6] {
            counter.asked(frame.scaled(by: Double(n)), frame: frame, began: 0)
        }
        XCTAssertEqual(counter.take(now: 1).droppedFrames, 1)
        counter.asked(frame, frame: frame, began: 1)
        counter.asked(frame.scaled(by: 7), frame: frame, began: 1)
        XCTAssertEqual(counter.take(now: 2).droppedFrames, 1)
    }

    func testLargeRequestGapAt120FPSDoesNotWrapTheHistory() {
        let counter = RenderStats(now: 0)
        counter.setPlaying(true, now: 0)
        let frame = FrameRate(120).frame
        // Missing 1...99. Frame 99 arrives late, then the next frame in order.
        for n in [0, 100, 99, 101] {
            counter.asked(frame.scaled(by: Double(n)), frame: frame, began: 0)
        }
        XCTAssertEqual(counter.take(now: 1).droppedFrames, 98)
    }

    func testSeekRejectsOldRequestAndGPUCompletionWhilePreservingLifetimeDrawCount() throws {
        let meter = PlaybackMeter(), counter = RenderStats(now: 0)
        let frame = FrameRate.fps60.frame
        XCTAssertNil(meter.sample(at: 0, from: counter))
        counter.asked(.zero, frame: frame, began: 0)
        meter.stop()
        counter.drew(frame, seconds: 0.05, began: 0.01)
        XCTAssertNil(meter.sample(at: 0.25, from: counter))
        counter.asked(frame, frame: frame, began: 0.01)
        counter.drew(.zero, seconds: 0.3, began: 0)
        for i in 0..<60 {
            let time = frame.scaled(by: Double(30 + i))
            let began = 0.25 + Double(i) / 60
            counter.asked(time, frame: frame, began: began)
            counter.drew(time, seconds: 0.004, began: began)
        }
        let stats = try XCTUnwrap(meter.sample(at: 1.25, from: counter))
        XCTAssertEqual(stats.framesDrawn, 62)
        XCTAssertEqual(stats.droppedFrames, 0)
        XCTAssertEqual(stats.framesPerSecond, 60)
        XCTAssertEqual(stats.slowestRenderMilliseconds, 4, accuracy: 0.001)
        XCTAssertEqual(stats.averageRenderMilliseconds, 4, accuracy: 0.001)
    }

    func testShuttleChangesWithoutPausingIsolateWindowsAndKeepDeliberateSkipsOutOfDropTotal() throws {
        let meter = PlaybackMeter(), counter = RenderStats(now: 0)
        let frame = FrameRate.fps30.frame
        XCTAssertNil(meter.sample(at: 0, from: counter))
        counter.drew(.zero, seconds: 0.1, began: 0)
        for (index, rate) in [2, -1, -2, 1].enumerated() {
            let start = Double(index) + 0.5
            meter.setRate(Double(rate))
            XCTAssertNil(meter.startedAt)
            XCTAssertNil(meter.sample(at: start, from: counter))
            XCTAssertEqual(meter.startedAt, start)
            for i in 0..<30 {
                let t = frame.scaled(by: Double(100 + i * rate))
                let now = start + Double(i) / 30
                counter.asked(t, frame: frame, began: now)
                counter.drew(t, seconds: 0.004, began: now)
            }
            meter.setRate(Double(rate))
            XCTAssertNil(meter.sample(at: start + 0.9, from: counter))
            let stats = try XCTUnwrap(meter.sample(at: start + 1, from: counter))
            XCTAssertEqual(stats.droppedFrames, 0)
            XCTAssertEqual(stats.framesPerSecond, 30)
            XCTAssertEqual(stats.slowestRenderMilliseconds, 4, accuracy: 0.001)
        }
    }
}
