import EditorCore
import XCTest
@testable import Editor

final class TimelineCutWindowTests: XCTestCase {
    func testOffscreenNeighbourGapAndLockedTrack() {
        let media = UUID()
        let clips = [0.0, 1, 2, 4].map {
            Clip(mediaID: media, start: Time(seconds: $0), duration: Time(seconds: 1))
        }
        var track = Track(kind: .video, name: "V1", clips: clips)
        let scale = TimelineScale(rate: .fps30, duration: Time(seconds: 5))
        let visible = scale.visible(track.clips, in: 145..<360)
        XCTAssertEqual(visible.startIndex, 2)
        XCTAssertTrue(track.acceptsIncomingTransition(at: visible.startIndex))
        XCTAssertFalse(track.acceptsIncomingTransition(at: 0))
        XCTAssertFalse(track.acceptsIncomingTransition(at: 3))
        track.locked = true
        XCTAssertFalse(track.acceptsIncomingTransition(at: visible.startIndex))
    }

    func testPinchOnlyVisitsMountedClipsUntilRelease() {
        let media = UUID()
        let clips = (0..<4000).map {
            Clip(mediaID: media, start: Time(seconds: Double($0) / 4), duration: Time(seconds: 0.25))
        }
        var scale = TimelineScale(rate: .fps30, duration: Time(seconds: 1000))
        func span(_ scale: TimelineScale) -> Range<CGFloat> {
            let bounds = CGRect(x: scale.x(Time(seconds: 500)), y: 0, width: 1024, height: 70)
            return TimelineClipWindow(bounds: bounds, rowHeight: 70, rowCount: 1,
                                      pointsPerSecond: scale.pointsPerSecond).span
        }
        let mounted = scale.visible(clips, in: span(scale)).indices
        var fullPass = 0, pinchPass = 0
        for tick in 0..<120 {
            scale.zoom(from: 72, by: pow(18.0, -CGFloat(tick) / 119))
            let window = span(scale)
            let all = scale.visible(clips, in: window).indices
            let stretched = scale.visible(clips, in: window, limitingTo: mounted).indices
            XCTAssertEqual(stretched, all.clamped(to: mounted))
            fullPass += all.count
            pinchPass += stretched.count
        }
        XCTAssertLessThan(pinchPass * 4, fullPass)
        XCTAssertGreaterThan(scale.visible(clips, in: span(scale)).count, mounted.count)
        XCTAssertTrue(scale.visible([], in: span(scale), limitingTo: mounted).isEmpty)
    }

    func testPinchReversalRestoresMountedClipsAndReleasesVisiblePoolEntries() {
        let media = UUID()
        let clips = (0..<20).map {
            Clip(mediaID: media, start: Time(seconds: Double($0)), duration: Time(seconds: 1))
        }
        var scale = TimelineScale(rate: .fps30, duration: Time(seconds: 20))
        func viewport(_ scale: TimelineScale) -> Range<CGFloat> {
            let centre = scale.x(Time(seconds: 10))
            return centre - 360..<centre + 360
        }
        let initial = scale.visible(clips, in: viewport(scale))
        let ids = Set(initial.map(\.id))
        var mounted = ids
        var hidden = Set<UUID>()
        var visibility = TimelinePinchVisibility()
        func setHidden(_ id: UUID, _ hide: Bool) {
            if hide { hidden.insert(id) } else { hidden.remove(id) }
        }
        for factor: CGFloat in [5, 2, 1, 0.5, 4] {
            scale.zoom(from: 72, by: factor)
            let expected = Set(scale.visible(clips, in: viewport(scale)).map(\.id)).intersection(ids)
            let stale = mounted.subtracting(expected)
            mounted.subtract(visibility.recyclable(stale, pinching: true, setHidden: setHidden))
            XCTAssertEqual(mounted.subtracting(hidden), expected)
            XCTAssertEqual(mounted, ids)
        }
        XCTAssertFalse(hidden.isEmpty)
        XCTAssertEqual(visibility.recyclable(mounted, pinching: false, setHidden: setHidden), ids)
        XCTAssertTrue(hidden.isEmpty, "Reused timeline views must be visible")
    }

    func testReplayAndSeeksPreserveEveryVisibleCut() {
        let buttons = (0..<64).map { i in
            CGRect(x: CGFloat(i) * 72 - 22, y: CGFloat(i % 3) * 70, width: 44, height: 44)
        }
        var clipWindow: TimelineClipWindow?
        var window: TimelineCutWindow?
        var shown: [Bool] = []
        var passes = 0
        // Ten seconds at 120 Hz, then jump back to the beginning and replay the same span.
        for tick in 0..<2400 {
            let x = CGFloat(tick % 1200) * 72 / 120
            let viewport = CGRect(x: x, y: 0, width: 960, height: 195)
            let clips = TimelineClipWindow(bounds: viewport, rowHeight: 70, rowCount: 3, pointsPerSecond: 72)
            if clipWindow != clips {
                clipWindow = clips
                window = nil
            }
            let expected = buttons.map { viewport.intersects($0) }
            if window?.covers(viewport, fadeIn: nil, fadeOut: nil, enabled: true) != true {
                var layout = TimelineCutWindow(bounds: viewport, fadeIn: nil, fadeOut: nil, enabled: true)
                for rect in buttons { layout.include(rect) }
                window = layout
                shown = expected
                passes += 1
            }
            XCTAssertEqual(shown, expected, "Tick \(tick)")
        }
        XCTAssertLessThan(passes, 100, "Avoid rechecking 64 buttons on every display tick")
    }

    func testVisibleGripsToolChangesAndScrollingRowsInvalidateLayout() {
        let bounds = CGRect(x: 100, y: 10, width: 360, height: 180)
        let grip = CGRect(x: 110, y: 40, width: 44, height: 44)
        var window = TimelineCutWindow(bounds: bounds, fadeIn: grip, fadeOut: nil, enabled: true)
        window.include(CGRect(x: 66, y: 40, width: 44, height: 44))
        XCTAssertTrue(window.covers(bounds.offsetBy(dx: 9, dy: 0), fadeIn: grip, fadeOut: nil, enabled: true))
        XCTAssertFalse(window.covers(bounds.offsetBy(dx: 10, dy: 0), fadeIn: grip, fadeOut: nil, enabled: true))
        XCTAssertFalse(window.covers(bounds.offsetBy(dx: 0, dy: 1), fadeIn: grip, fadeOut: nil, enabled: true))
        XCTAssertFalse(window.covers(bounds, fadeIn: nil, fadeOut: nil, enabled: true))
        XCTAssertFalse(window.covers(bounds, fadeIn: grip, fadeOut: grip, enabled: true))
        XCTAssertFalse(window.covers(bounds, fadeIn: grip, fadeOut: nil, enabled: false))
        XCTAssertFalse(window.covers(bounds.insetBy(dx: 1, dy: 0), fadeIn: grip, fadeOut: nil, enabled: true))
    }
}
