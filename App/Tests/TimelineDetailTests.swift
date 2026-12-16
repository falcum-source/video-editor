import EditorCore
import XCTest
@testable import Editor

final class TimelineDetailTests: XCTestCase {
    func testRealFrameTicksAcrossFitNormalAndMaximumZoom() {
        for rate in [FrameRate.fps24, .fps25, .ntsc24, .ntsc30, .fps30, .fps50, .fps60, .ntsc60, FrameRate(120)] {
            let nominal = Int64(rate.framesPerSecond.rounded())
            for zoom: CGFloat in [0.025, 1, 4, 16, 32, 72, 99, 102, 255, 414, 840, 2048] {
                let scale = TimelineScale(rate: rate, duration: Time(seconds: 72_000), pointsPerSecond: zoom)
                let plan = TimelineTickPlan(scale)
                if zoom <= 99 { XCTAssertEqual(plan.major % nominal, 0) }
                if zoom == 72 { XCTAssertEqual(plan.major, nominal * 2) }
                if zoom >= 840 { XCTAssertEqual(plan.minor, 1) }
                XCTAssertEqual(plan.major % plan.minor, 0)
                let left = scale.x(rate.time(ofFrame: nominal * 5_000)) - 503.25
                var previous = -CGFloat.infinity
                var previousLabel = -CGFloat.infinity
                var count = 0
                plan.draw(scale: scale, left: left, width: 1194) { x, height, label in
                    count += 1
                    let frame = scale.time(x + left)
                    XCTAssertEqual(scale.x(frame) - left, x, accuracy: 1e-6)
                    XCTAssertGreaterThanOrEqual(x - previous, 6.9999)
                    previous = x
                    if let label {
                        XCTAssertEqual(height, 8)
                        XCTAssertEqual(label, rate.timecode(frame))
                        XCTAssertGreaterThanOrEqual(x - previousLabel, 99.9999)
                        previousLabel = x
                    }
                }
                XCTAssertGreaterThan(count, 0)
                XCTAssertLessThan(count, 180)
            }
        }
    }

    func testNoTicksInPaddingBeyondLastFrame() {
        let rate = FrameRate.ntsc30
        let scale = TimelineScale(rate: rate, duration: rate.time(ofFrame: 9), pointsPerSecond: 2048)
        var frames = [Int64]()
        TimelineTickPlan(scale).draw(scale: scale, left: -280, width: 1600) { x, _, _ in
            frames.append(rate.frameIndex(at: scale.time(x - 280)))
        }
        XCTAssertEqual(frames, Array(0...9))
    }

    func testStatusAndSourceBadgesYieldToShortNames() {
        var clip = Clip(mediaID: UUID(), start: .zero, duration: Time(seconds: 5))
        clip.audioStream = 1
        XCTAssertEqual(TimelineClipHeader.route(clip, count: 2), "#2")
        XCTAssertNil(TimelineClipHeader.route(clip, count: 1))
        clip.audioStream = Clip.allAudioStreams
        XCTAssertEqual(TimelineClipHeader.route(clip, count: 3), "Mix")
        for route in ["#2", nil] {
            let compact = TimelineClipHeader(width: 44, labelled: false, disabled: false, linked: false,
                                             nested: false, grouped: false, route: route, effects: true)
            XCTAssertEqual(compact.badges.map(\.value), [route ?? "FX"])
            XCTAssertGreaterThanOrEqual(compact.title.width, 18)
        }
        for width in 1...310 {
            let strip = TimelineClipHeader(width: CGFloat(width), labelled: true, disabled: true,
                                           linked: true, nested: true, grouped: true, route: "Mix", effects: true)
            var used = [CGRect]()
            for frame in [strip.title] + (strip.icons + strip.badges).map(\.frame) where !frame.isEmpty {
                XCTAssertGreaterThanOrEqual(frame.minX, 5)
                XCTAssertLessThanOrEqual(frame.maxX, CGFloat(width))
                XCTAssertLessThanOrEqual(frame.maxY, 18)
                XCTAssertFalse(used.contains { !$0.intersection(frame).isEmpty })
                used.append(frame)
            }
            if width >= 44 { XCTAssertGreaterThanOrEqual(strip.title.width, 18) }
            if width >= 200 {
                XCTAssertEqual(strip.badges.map(\.value), ["Mix", "FX"])
                XCTAssertEqual(strip.icons.count, 4)
            }
        }
    }
}
