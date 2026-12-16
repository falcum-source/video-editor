import EditorCore
import XCTest
@testable import Editor

final class PreviewStopTests: XCTestCase {
    private let duration = Time(seconds: 56.67)

    func testTerminalInterruptionWinsAgainstDelayedClockWithoutRoundingEarly() {
        let tick = Time(flicks: 1)
        for boundary in [duration, duration - tick] {
            for offset in [-1, 0, 1] {
                let now = boundary + Time(flicks: Int64(offset))
                let stopped = PreviewStop.capture(playing: true, seeking: false, stepping: false,
                                                   reverse: false, duration: duration) { (now, boundary) }
                XCTAssertEqual(stopped, PreviewStop(position: offset < 0 ? now : duration, terminal: offset >= 0))
            }
        }
    }

    func testOnlyMovingPlayerOwnsPosition() {
        for playing in [false, true] {
            for seeking in [false, true] {
                for stepping in [false, true] where !playing || seeking || stepping {
                    let stopped = PreviewStop.capture(playing: playing, seeking: seeking, stepping: stepping,
                                                       reverse: false, duration: duration) {
                        XCTFail("Do not read a stale clock over a pending or paused target")
                        return (self.duration, self.duration)
                    }
                    XCTAssertNil(stopped)
                }
            }
        }
    }

    func testPauseFollowsItemAtAnySubframeAndReverseStopsAtZero() {
        func stopped(_ time: Time?, reverse: Bool = false) -> PreviewStop? {
            PreviewStop.capture(playing: true, seeking: false, stepping: false, reverse: reverse,
                                duration: duration) { time.map { ($0, nil) } }
        }
        let at = Time(seconds: 42.53)
        XCTAssertNil(stopped(nil))
        XCTAssertEqual(stopped(at), PreviewStop(position: at, terminal: false))
        XCTAssertEqual(stopped(at, reverse: true), PreviewStop(position: at, terminal: false))
        XCTAssertEqual(stopped(duration), PreviewStop(position: duration, terminal: true))
        XCTAssertEqual(stopped(.zero, reverse: true), PreviewStop(position: .zero, terminal: true))
        XCTAssertEqual(stopped(.zero), PreviewStop(position: .zero, terminal: false))
    }
}
