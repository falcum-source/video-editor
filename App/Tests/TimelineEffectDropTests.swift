import EditorCore
import Foundation
import XCTest
@testable import Editor

final class TimelineEffectDropTests: XCTestCase {
    private let screen = CGRect(x: 88, y: 44, width: 310, height: 149)

    private func fixture(_ rate: FrameRate = .fps30) throws -> (Project, Clip, Clip) {
        var p = Project(name: "Effects", settings: ProjectSettings(frameRate: rate))
        let item = MediaItem(name: "View", kind: .video, fileName: "view.mov",
                             duration: rate.time(ofFrame: 90), frameRate: rate, hasAudio: false)
        p.media = [item]
        let row = p.videoTracks[0].id
        let first = try p.insert(media: item.id, inTrack: row, at: .zero)
        let second = try p.insert(media: item.id, inTrack: row, at: first.end)
        _ = try p.insert(media: item.id, inTrack: row, at: rate.time(ofFrame: 240))
        return (p, first, second)
    }

    func testActualCutEdgesAndClippedOutlineAcrossZoomAndScroll() throws {
        for rate in [FrameRate.ntsc24, .ntsc30, .fps60, FrameRate(120)] {
            let (p, first, second) = try fixture(rate)
            for zoom: CGFloat in [4, 72, 411.5, 2048] {
                let scale = TimelineScale(rate: rate, duration: p.duration, pointsPerSecond: zoom)
                let offset = CGPoint(x: scale.x(second.start) + 0.75, y: 31)
                let cut = screen.midX - 0.75
                func hit(_ x: CGFloat) -> TimelineEffectTarget? {
                    TimelineEffectTarget(point: CGPoint(x: x, y: screen.minY + 10), viewport: screen,
                                         offset: offset, rowHeight: 70, rows: p.videoTracks, scale: scale)
                }
                let left = try XCTUnwrap(hit(cut - 0.125))
                let right = try XCTUnwrap(hit(cut))
                XCTAssertEqual(left.clip, first.id)
                XCTAssertEqual(right.clip, second.id)
                XCTAssertEqual(left.outline.maxX, cut, accuracy: 0.0001)
                XCTAssertEqual(right.outline.minX, cut, accuracy: 0.0001)
                XCTAssertTrue(screen.contains(left.outline))
                XCTAssertTrue(screen.contains(right.outline))
                XCTAssertEqual(left.outline.height, 37)
            }
        }
    }

    func testRulerHeadersPaddingGapsLockedVideoAndAudioHaveNoTarget() throws {
        var (p, first, _) = try fixture()
        let scale = TimelineScale(rate: .fps30, duration: p.duration, pointsPerSecond: 20)
        let x = screen.midX
        func hit(_ x: CGFloat, _ y: CGFloat, scroll: CGFloat = 0) -> TimelineEffectTarget? {
            TimelineEffectTarget(point: CGPoint(x: x, y: y), viewport: screen, offset: CGPoint(x: 0, y: scroll),
                                 rowHeight: 70, rows: p.videoTracks + p.audioTracks, scale: scale)
        }
        XCTAssertEqual(hit(x, 70)?.clip, first.id)
        XCTAssertNil(hit(x - 0.1, 70))
        XCTAssertNil(hit(x + 125, 70))
        XCTAssertNil(hit(12, 70))
        XCTAssertNil(hit(x, 43))
        XCTAssertNil(hit(x, 45))
        XCTAssertNil(hit(x, 112))
        XCTAssertNil(hit(x, 134))
        XCTAssertNil(hit(x, 64, scroll: 70))
        XCTAssertNil(hit(x, 64, scroll: 400))
        XCTAssertNil(hit(x, screen.maxY))
        p.tracks[0].locked = true
        XCTAssertNil(hit(x, 70))
    }

    func testDropEditsOnlyHighlightedClipAndUndoesOnce() throws {
        let (p, selected, other) = try fixture()
        let scale = TimelineScale(rate: .fps30, duration: p.duration)
        let target = try XCTUnwrap(TimelineEffectTarget(point: CGPoint(x: screen.midX, y: 90), viewport: screen,
                                                        offset: CGPoint(x: 224, y: 0), rowHeight: 70,
                                                        rows: p.videoTracks, scale: scale))
        XCTAssertEqual(target.clip, other.id)
        XCTAssertTrue(target.accepts(p))
        var locked = p
        locked.tracks[0].locked = true
        XCTAssertFalse(target.accepts(locked))
        var history = History(p)
        try history.perform("Add effect") { _ = try $0.addEffect(.crop, to: target.clip) }
        XCTAssertEqual(history.project.clip(selected.id), selected)
        XCTAssertEqual(history.project.clip(other.id)?.effects.map(\.kind), [.crop])
        XCTAssertEqual(history.project.clip(other.id)?.start, other.start)
        XCTAssertTrue(history.undo())
        XCTAssertEqual(history.project, p)
        XCTAssertFalse(history.undo())
    }

    func testRejectsMismatchedWindowProjectSequenceOrSelection() throws {
        let (p, a, b) = try fixture()
        let session = UUID()
        for selection in [nil, a.id] {
            let source = EffectDragSnapshot(project: p, path: [], selection: selection)
            let type = EffectDragSnapshot.type(session: session, selection: selection)
            XCTAssertTrue(EffectDragSnapshot.isEffectType(type))
            XCTAssertFalse(EffectDragSnapshot.isEffectType("public.movie"))
            XCTAssertNotEqual(type, EffectDragSnapshot.type(session: UUID(), selection: selection))
            XCTAssertNotEqual(type, EffectDragSnapshot.type(session: session, selection: b.id))
            XCTAssertTrue(source.matches(p, path: [], selection: selection))
            XCTAssertFalse(source.matches(p, path: [], selection: b.id))
            XCTAssertFalse(source.matches(p, path: [UUID()], selection: selection))
            var changed = p
            changed.tracks[0].clips.removeAll { $0.id == b.id }
            XCTAssertFalse(source.matches(changed, path: [], selection: selection))
        }
    }
}
