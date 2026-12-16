import EditorCore
import XCTest
@testable import Editor

final class RecordingCadenceTests: XCTestCase {
    func testOnlyVerifiedRegularRepeatsQualify() {
        let a = FrameRate.fps30.frame
        let b = FrameRate.fps60.frame
        XCTAssertEqual(PictureHold(minimum: a, nominal: a).uniqueFrame(for: b), a)
        let ntsc = FrameRate.ntsc30.frame
        XCTAssertEqual(PictureHold(minimum: ntsc, nominal: ntsc).uniqueFrame(for: FrameRate.ntsc60.frame), ntsc)
        XCTAssertNil(PictureHold(minimum: b, nominal: a).uniqueFrame(for: b))
        XCTAssertNil(PictureHold(minimum: b, nominal: b).uniqueFrame(for: a))
        XCTAssertNil(PictureHold(minimum: a, nominal: a).uniqueFrame(for: a))
        XCTAssertNil(PictureHold(minimum: ntsc, nominal: ntsc).uniqueFrame(for: b))
        XCTAssertNil(PictureHold(minimum: a).uniqueFrame(for: b))
        XCTAssertNil(PictureHold(nominal: a).uniqueFrame(for: b))
    }

    func testAutomaticQualityIgnoresHeldPicturesAndStillRespondsToMissedDraws() {
        for fps in [30, 60] {
            let frame = FrameRate(Int64(fps * 2)).frame
            let source = FrameRate(Int64(fps)).frame
            for busy in [false, true] {
                let counter = RenderStats(now: 0)
                counter.setPlaying(true, now: 0)
                var policy = AdaptivePreviewPolicy()
                policy.playbackStarted(at: 0)
                for second in 0..<10 {
                    for index in 0..<fps {
                        if busy && [5, 11, 19, 21].contains(index) { continue }
                        let swap = index == 2 ? 1 : (index == 3 ? -1 : 0)
                        let time = source.scaled(by: Double(second * fps + index + swap))
                        counter.asked(time, frame: frame, sourceFrame: source)
                        counter.drew(time, seconds: 0.002)
                    }
                    let now = Double(second + 1)
                    let stats = counter.take(now: now)
                    XCTAssertEqual(stats.droppedFrames, busy ? 4 * (second + 1) : 0)
                    XCTAssertEqual(stats.targetFramesPerSecond, Double(fps), accuracy: 0.001)
                    policy.observe(PlaybackSample(framesPerSecond: stats.framesPerSecond,
                                                  targetFramesPerSecond: stats.targetFramesPerSecond,
                                                  averageRenderMilliseconds: stats.averageRenderMilliseconds,
                                                  droppedFrames: stats.droppedFrames, framesDrawn: stats.framesDrawn), at: now)
                }
                XCTAssertEqual(policy.level > 0, busy)
            }
        }
    }

    func testSeekCanStartOnSecondHalfOfRepeatAndFullRateDrawsRestoreProjectBudget() {
        let frame = FrameRate.fps60.frame, source = FrameRate.fps30.frame
        let counter = RenderStats(now: 0)
        func ask(_ indices: [Int]) {
            for index in indices {
                counter.asked(frame.scaled(by: Double(index)), frame: frame, sourceFrame: source)
            }
        }
        counter.setPlaying(true, now: 0)
        ask([1, 2, 4, 6, 8])
        XCTAssertEqual(counter.take(now: 1).targetFramesPerSecond, 30, accuracy: 0.001)
        ask([9, 10, 12, 13])
        let full = counter.take(now: 2)
        XCTAssertEqual(full.droppedFrames, 1)
        XCTAssertEqual(full.targetFramesPerSecond, 0, "Player supplies project rate")
        counter.setPlaying(false)
        counter.setPlaying(true, now: 3)
        ask([0, 2, 4, 6])
        XCTAssertEqual(counter.take(now: 4).targetFramesPerSecond, 30, accuracy: 0.001)
        counter.setPlaying(false)
        counter.setPlaying(true, now: 5)
        ask([0, 1, 2, 3, 5, 6])
        let repeated = counter.take(now: 6)
        XCTAssertEqual(repeated.targetFramesPerSecond, 0)
        XCTAssertEqual(repeated.droppedFrames, 2)
    }
}
