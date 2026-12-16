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

    func testPlaybackAcrossDenseCutsAndLongRecordings() {
        // A 1280-point iPad minus the track headers. Three picture tracks
        // and two audio tracks share the same 25-minute timeline.
        let media = UUID()
        let scale = TimelineScale(rate: .fps30, duration: Time(seconds: 1500))
        let rows: [[Clip]] = [1.0, 0.5, 750, 750, 7.5].map { seconds in
            (0..<Int(1500 / seconds)).map { index in
                Clip(mediaID: media, start: Time(seconds: Double(index) * seconds), duration: Time(seconds: seconds))
            }
        }
        var previous: TimelineClipWindow?
        var mounted: [UUID: Range<CGFloat>] = [:]
        var layouts = 0, tiles = 0, waveforms = 0, peak = 0
        for tick in 0..<(120 * 120) {
            let bounds = CGRect(x: CGFloat(tick) * 72 / 120, y: 0, width: 1186, height: 350)
            let window = TimelineClipWindow(bounds: bounds, rowHeight: 70, rowCount: rows.count,
                                            pointsPerSecond: scale.pointsPerSecond, previous: previous)
            // Even a cut centred just outside the frame must still be mounted.
            XCTAssertLessThanOrEqual(window.span.lowerBound, bounds.minX - 593 - 22)
            XCTAssertGreaterThanOrEqual(window.span.upperBound, bounds.minX + 593 + 22)
            guard window != previous else { continue }
            previous = window
            layouts += 1
            var next: [UUID: Range<CGFloat>] = [:]
            for row in window.rows {
                for clip in scale.visible(rows[row], in: window.span) {
                    let slice = (scale.x(clip.start)..<scale.x(clip.end)).clamped(to: window.span)
                    next[clip.id] = slice
                    // As in paint(), only new or reframed slices request media.
                    guard mounted[clip.id] != slice else { continue }
                    if row < 3 { tiles += Int(ceil((slice.upperBound - slice.lowerBound) / 72)) }
                    else { waveforms += 1 }
                }
            }
            mounted = next
            peak = max(peak, mounted.count)
        }
        XCTAssertLessThan(layouts, 35)
        XCTAssertLessThan(tiles, 1250)
        XCTAssertLessThan(waveforms, 115)
        XCTAssertLessThan(peak, 80)
    }

    func testSmallReversalsKeepSlicesButSeeksZoomAndRowsRefresh() {
        func window(_ x: CGFloat, y: CGFloat = 0, width: CGFloat = 1186,
                    zoom: CGFloat = 72, previous: TimelineClipWindow? = nil) -> TimelineClipWindow {
            TimelineClipWindow(bounds: CGRect(x: x, y: y, width: width, height: 140),
                               rowHeight: 70, rowCount: 10, pointsPerSecond: zoom, previous: previous)
        }
        let start = window(849)
        for delta: CGFloat in [-1, 1, -12, 12] {
            XCTAssertEqual(window(849 + delta, previous: start), start)
        }
        let next = window(8000, previous: start)
        XCTAssertTrue(next.span.contains(8593))
        XCTAssertEqual(window(7980, previous: next), next)
        let back = window(849, previous: next)
        XCTAssertTrue(back.span.contains(256))
        XCTAssertEqual(window(860, previous: back), back)
        XCTAssertNotEqual(window(849, width: 960, previous: start), start)
        XCTAssertNotEqual(window(849, zoom: 144, previous: start), start)
        for zoom: CGFloat in [0.1, 4, 12, 36] {
            let dense = window(849, zoom: zoom, previous: start)
            let forward = window(1000, zoom: zoom, previous: dense)
            for span in [dense.span, forward.span] {
                XCTAssertLessThanOrEqual(span.upperBound - span.lowerBound, 1186 + 288)
            }
        }
        let down = window(849, y: 140, previous: start)
        XCTAssertEqual(down.rows, 2..<4)
        XCTAssertEqual(down.span, start.span)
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
            let clips = TimelineClipWindow(bounds: viewport, rowHeight: 70, rowCount: 3,
                                           pointsPerSecond: 72, previous: clipWindow)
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

    func testVerticalAndDiagonalScrollKeepCutVisibilityInSyncBetweenRowChanges() {
        // Scroll in both directions over the exact top/bottom edge contacts.
        let buttons = (0..<280).map { i in
            CGRect(x: CGFloat(i % 20) * 72 - 22, y: CGFloat(i / 20) * 70 + 2, width: 44, height: 44)
        }
        var clipWindow: TimelineClipWindow?
        var cutWindow: TimelineCutWindow?
        var shown: [Bool] = []
        var passes = 0
        for tick in 0..<1200 {
            let y = CGFloat(min(tick, 1200 - tick)) * 0.5
            let bounds = CGRect(x: tick < 600 ? 0 : y, y: y, width: 1186, height: 350)
            let clips = TimelineClipWindow(bounds: bounds, rowHeight: 70, rowCount: 14,
                                           pointsPerSecond: 72, previous: clipWindow)
            if clips != clipWindow { cutWindow = nil; clipWindow = clips }
            if cutWindow?.covers(bounds, fadeIn: nil, fadeOut: nil, enabled: true) != true {
                var next = TimelineCutWindow(bounds: bounds, fadeIn: nil, fadeOut: nil, enabled: true)
                for button in buttons { next.include(button) }
                shown = buttons.map { bounds.intersects($0) }
                cutWindow = next
                passes += 1
            }
            XCTAssertEqual(shown, buttons.map { bounds.intersects($0) }, "Tick \(tick)")
        }
        XCTAssertLessThan(passes, 120)
    }

    func testHiddenCutWindowSurvivesPinchButInvalidatesOnRelease() {
        let bounds = CGRect(x: 180, y: 0, width: 1186, height: 350)
        let hidden = TimelineCutWindow(bounds: bounds, fadeIn: nil, fadeOut: nil, enabled: false)
        for step in 0..<240 {
            let viewport = bounds.offsetBy(dx: CGFloat(step * 15), dy: 75)
            XCTAssertTrue(hidden.covers(viewport, fadeIn: nil, fadeOut: nil, enabled: false))
            XCTAssertFalse(hidden.covers(viewport, fadeIn: nil, fadeOut: nil, enabled: true))
        }
    }
}
