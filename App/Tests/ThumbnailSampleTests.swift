import EditorCore
import XCTest
@testable import Editor

final class ThumbnailSampleTests: XCTestCase {
    func testFreezeAndReversedCutShowTheOriginalFrameEvenOnABucketBoundary() {
        var clip = Clip(mediaID: UUID(), start: Time(seconds: 10), duration: Time(seconds: 0.1))
        clip.sourceStart = Time(seconds: 0.4)
        clip.reversed = true
        let edge = Time(seconds: 0.5) - Time(flicks: 1)
        let first = ThumbnailSample.tile(at: clip.sourceTime(at: clip.start), in: clip.sourceRange, reversed: true)
        XCTAssertEqual(first, ThumbnailSample(edge, exact: true))
        XCTAssertEqual(ThumbnailSample.endpoint(of: clip, at: clip.start, duration: Time(seconds: 5)), edge)
        clip.freeze = true
        let hold = ThumbnailSample.tile(at: clip.sourceTime(at: clip.end), in: clip.sourceRange, reversed: true)
        XCTAssertEqual(hold, ThumbnailSample(clip.sourceStart, exact: true))
        XCTAssertEqual(ThumbnailSample.endpoint(of: clip, at: clip.end, duration: Time(seconds: 5)), clip.sourceStart)
        XCTAssertNotEqual(hold.time, ThumbnailSample(clip.sourceStart, exact: false).time)
    }

    func testTrimmedRampsCannotUseKeyframesOutsideTheCutAndShareInteriorSamples() {
        var clip = Clip(mediaID: UUID(), start: Time(seconds: 2), duration: Time(seconds: 5))
        clip.sourceStart = Time(seconds: 0.39)
        clip.speedRamp = [SpeedKey(time: .zero, speed: 0.25, easing: .easeInOut),
                          SpeedKey(time: clip.duration, speed: 2)]
        for reversed in [false, true] {
            clip.reversed = reversed
            let range = clip.sourceRange
            var last: ThumbnailSample?
            var runs = 0
            for i in 0..<1000 {
                let at = clip.start + clip.duration.scaled(by: Double(i) / 1000)
                let frame = ThumbnailSample.tile(at: clip.sourceTime(at: at), in: range, reversed: reversed)
                let tolerance = frame.exact ? Time.zero : ThumbnailSample.step
                XCTAssertGreaterThanOrEqual(frame.time - tolerance, range.start)
                XCTAssertLessThan(frame.time + tolerance, range.end)
                if last != frame { runs += 1 }
                last = frame
            }
            XCTAssertLessThanOrEqual(runs, Int(range.duration.seconds / ThumbnailSample.step.seconds) + 2)
            let middle = ThumbnailSample.tile(at: Time(seconds: 2.17), in: range, reversed: reversed)
            XCTAssertEqual(middle, ThumbnailSample(Time(seconds: 2), exact: false))
        }
    }

    func testSlipOnlyQueuesLatestFrameAndCanReturnToInFlightSample() {
        var requests = SlipFrameRequests()
        XCTAssertEqual(requests.request(.zero), .zero)
        for i in 1...1000 { XCTAssertNil(requests.request(Time(flicks: Int64(i)))) }
        XCTAssertEqual(requests.finished(), Time(flicks: 1000))
        XCTAssertNil(requests.request(.zero))
        XCTAssertNil(requests.request(Time(flicks: 1000)))
        XCTAssertNil(requests.finished())
        XCTAssertEqual(requests.request(.zero), .zero)
        XCTAssertNil(requests.finished())
    }
}
