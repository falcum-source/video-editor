import EditorCore
import XCTest
@testable import Editor

final class TrackHeaderStateTests: XCTestCase {
    func testWidthThresholdAndCompactPreferenceKeepTimeCentredAcrossResizes() {
        for width in stride(from: CGFloat(320), through: 1450, by: 1) {
            for pad in [true, false] {
                for direct in [true, false] {
                    let mode = TrackHeaderMode(width: width, pad: pad, direct: direct)
                    let gutter = mode.gutter(width: width)
                    XCTAssertEqual(gutter, pad && direct && width >= 1024 ? 176 : width < 460 ? 88 : 94)
                    XCTAssertGreaterThanOrEqual(gutter / (mode == .expanded ? 4 : 2), 44)
                }
            }
        }
        for rate in [FrameRate.ntsc24, .ntsc30, .fps60, FrameRate(120)] {
            let position = rate.time(ofFrame: 54_321)
            for zoom: CGFloat in [0.25, 4, 72, 2048] {
                let scale = TimelineScale(rate: rate, duration: Time(seconds: 3_600), pointsPerSecond: zoom)
                let offset = scale.x(position)
                for width: CGFloat in [1024, 1023, 768, 1280] {
                    for direct in [true, false] {
                        let mode = TrackHeaderMode(width: width, pad: true, direct: direct)
                        let gutter = mode.gutter(width: width)
                        let viewport = CGRect(x: gutter, y: 44, width: width - gutter, height: 200)
                        let underFinger = offset + viewport.midX - viewport.minX - viewport.width / 2
                        XCTAssertEqual(scale.time(underFinger), position)
                    }
                }
            }
        }
    }

    func testClipChangesReuseControlsUntilStatusOrMenuChanges() {
        var rows = [Track(kind: .video, name: "V2"), Track(kind: .video, name: "V1"),
                    Track(kind: .audio, name: "Dialogue")]
        let initial = TrackHeaderState(rows, at: 1)
        XCTAssertTrue(initial.moveUp)
        XCTAssertFalse(initial.moveDown)
        rows[1].clips = [Clip(mediaID: UUID(), start: .zero, duration: Time(seconds: 3))]
        XCTAssertEqual(initial, TrackHeaderState(rows, at: 1))
        rows[1].clips[0].start = Time(seconds: 1)
        XCTAssertTrue(TrackHeaderState(rows, at: 1).closeGaps)
        rows[1].locked = true
        XCTAssertFalse(TrackHeaderState(rows, at: 1).closeGaps)
        rows[1].clips = []
        rows[1].locked = false
        for key in [\Track.hidden, \.locked, \.muted, \.syncLocked] {
            rows[1][keyPath: key] = true
            XCTAssertNotEqual(initial, TrackHeaderState(rows, at: 1))
            rows[1][keyPath: key] = false
        }
        rows.removeFirst()
        XCTAssertNotEqual(initial, TrackHeaderState(rows, at: 0))
        XCTAssertFalse(TrackHeaderState(rows, at: 0).moveUp)
    }
}
