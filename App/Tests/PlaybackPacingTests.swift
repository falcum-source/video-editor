import EditorCore
import XCTest
@testable import Editor

final class PlaybackPacingTests: XCTestCase {
    func testWaitingDoesNotHideRealDropsOrTurnIntoQuietPlayback() throws {
        let counter = RenderStats(now: 0)
        let meter = PlaybackMeter()
        let rate = FrameRate.fps60
        XCTAssertNil(meter.sample(at: 0, from: counter))
        for i in 0..<60 where i != 12 {
            if i == 30 {
                meter.setWaiting(true, at: 0.5)
                meter.setWaiting(true, at: 1)
                XCTAssertNil(meter.sample(at: 60, from: counter))
                meter.setWaiting(false, at: 60.5)
            }
            let t = rate.time(ofFrame: Int64(i))
            counter.asked(t, frame: rate.frame)
            counter.drew(t, seconds: 0.021)
        }
        let sample = try XCTUnwrap(meter.sample(at: 61, from: counter))
        XCTAssertEqual(sample.framesPerSecond, 59)
        XCTAssertEqual(sample.droppedFrames, 1)
        XCTAssertEqual(sample.averageRenderMilliseconds, 21, accuracy: 0.01)
        meter.setWaiting(true, at: 61.75)
        meter.stop()
        meter.setWaiting(false, at: 70)
        XCTAssertNil(meter.sample(at: 71, from: counter))
        counter.drew(.zero, seconds: 0.004)
        XCTAssertEqual(meter.sample(at: 72, from: counter)?.framesPerSecond, 1)
    }

    func testBurstyCaptureDoesNotLowerQualityForDecoderWaits() {
        // Two minutes per project rate. Uneven source presentation times,
        // repeated layer redraws, and a 375 ms decoder wait every six seconds.
        for fps in [30, 60, 120] {
            let frame = FrameRate(Int64(fps)).frame
            var policy = AdaptivePreviewPolicy()
            let counter = RenderStats(now: 0)
            let meter = PlaybackMeter()
            var samples = 0, pictures = 0
            policy.playbackStarted(at: 0)
            for tick in 0..<(120 * 120) {
                let now = Double(tick) / 120
                let phase = tick % 720
                if phase == 390 { meter.setWaiting(true, at: now) }
                if phase == 435 { meter.setWaiting(false, at: now) }
                if tick % 300 == 0 { meter.invalidate() }
                if let stats = meter.sample(at: now, from: counter) {
                    samples += 1
                    let sample = PlaybackSample(framesPerSecond: stats.framesPerSecond,
                                                targetFramesPerSecond: Double(fps),
                                                averageRenderMilliseconds: stats.averageRenderMilliseconds,
                                                droppedFrames: stats.droppedFrames, framesDrawn: stats.framesDrawn)
                    policy.observe(sample, at: now)
                    XCTAssertEqual(stats.droppedFrames, 0)
                }
                guard !(390..<435).contains(phase), tick % (120 / fps) == 0 else { continue }
                let jitter = (pictures % 5 - 2) * 100_000
                let time = Time(flicks: Int64(pictures + 1) * frame.flicks + Int64(jitter))
                counter.asked(time, frame: frame, began: now)
                counter.drew(time, seconds: 0.003, began: now)
                pictures += 1
            }
            XCTAssertGreaterThan(samples, 108)
            XCTAssertNil(policy.changedAt, "Decoder pauses alone should not resize an otherwise fast preview")
        }
    }

    func testUnmeasuredAutomaticWindowRespectsPressure() {
        let size = CGSize(width: 3840, height: 2160)
        XCTAssertEqual(PreviewQuality.auto.renderSize(project: size, viewPixels: nil, adaptive: 0.75),
                       CGSize(width: 2880, height: 1620))
        XCTAssertEqual(PreviewQuality.auto.renderSize(project: size, viewPixels: .zero, adaptive: 0.5),
                       CGSize(width: 1920, height: 1080))
        XCTAssertEqual(PreviewQuality.full.renderSize(project: size, viewPixels: nil, adaptive: 0.5), size)
        XCTAssertEqual(PreviewQuality.auto.renderSize(project: size, viewPixels: nil), size)
    }
}
