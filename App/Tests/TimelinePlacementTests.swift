import EditorCore
import XCTest
@testable import Editor

final class TimelinePlacementTests: XCTestCase {
    private func fixture() throws -> (Project, Clip, Clip) {
        let rate = FrameRate.ntsc30
        var p = Project(name: "Timeline", settings: ProjectSettings(frameRate: rate))
        let file = MediaItem(name: "Game", kind: .video, fileName: "game.mov", duration: rate.time(ofFrame: 60),
                             width: 1920, height: 1080, frameRate: rate, hasAudio: true)
        p.media = [file]
        let video = p.videoTracks[0].id
        let first = try p.insert(media: file.id, inTrack: video, at: .zero)
        let second = try p.insert(media: file.id, inTrack: video, at: rate.time(ofFrame: 60))
        _ = try p.insert(media: file.id, inTrack: video, at: rate.time(ofFrame: 180))
        _ = p.addTrack(.video)
        _ = p.addTrack(.audio)
        return (p, first, second)
    }

    func testDragPreviewPreservesEverySnappedFrameAndDetectsLaneChanges() throws {
        let (original, first, _) = try fixture()
        let rate = original.settings.frameRate
        let scale = TimelineScale(rate: rate, duration: original.duration, pointsPerSecond: 480)
        let drag = try XCTUnwrap(TimelineDrag(mode: .start, id: first.id, origin: .zero, project: original,
                                              scale: scale, playhead: original.duration))
        var last: TimelineDrag.Preview?
        var latest = original
        var updates = 0
        for tick in 0...240 {
            let x = CGFloat(min(tick, 240 - tick)) / 2
            let preview = drag.preview(at: x, destination: nil)
            XCTAssertTrue(preview.valid)
            if preview != last || tick == 240 {
                try drag.apply(to: &latest, track: preview.track, time: preview.time)
                last = preview
                updates += 1
            }
            var expected = original
            try drag.apply(to: &expected, track: drag.originalTrack, x: x)
            XCTAssertEqual(latest, expected)
        }
        XCTAssertEqual(latest, original)
        XCTAssertLessThan(updates, 16)

        let move = try XCTUnwrap(TimelineDrag(mode: .move, id: first.id, origin: .zero, project: original,
                                              scale: scale, playhead: original.duration))
        let home = move.preview(at: 0, destination: original.videoTracks[0])
        XCTAssertTrue(home.valid)
        XCTAssertNotEqual(home, move.preview(at: 0, destination: original.videoTracks[1]))
        XCTAssertNotEqual(home, move.preview(at: 0, destination: nil))
        XCTAssertFalse(move.preview(at: 0, destination: original.audioTracks[0]).valid)
    }

    func testSplitEdgeDragRestoresLinkAtOriginAndHonoursLockedPartner() throws {
        var (project, first, _) = try fixture()
        let original = project
        let audio = try XCTUnwrap(project.linkedClips(of: first.id).first { $0.id != first.id })
        let scale = TimelineScale(rate: project.settings.frameRate, duration: project.duration, pointsPerSecond: 120)
        for (clip, mode, distance) in [(first, TimelineDrag.Mode.start, CGFloat(60)), (audio, .end, -60)] {
            var drag = try XCTUnwrap(TimelineDrag(mode: mode, id: clip.id, origin: .zero, project: project,
                                                  scale: scale, playhead: .zero, tool: .splitEdit))
            XCTAssertEqual(drag.prepare(in: project, selected: [], playhead: .zero, beats: false), [clip.id])
            try drag.apply(to: &project, track: drag.originalTrack, x: distance)
            let partner = clip.id == first.id ? audio : first
            XCTAssertEqual(project.clip(partner.id)?.range, partner.range)
            XCTAssertNotEqual(project.clip(clip.id)?.range, clip.range)
            XCTAssertNil(project.clip(partner.id)?.linkID)
            XCTAssertNil(project.clip(clip.id)?.linkID)
            XCTAssertTrue(project.problems().isEmpty)
            try drag.apply(to: &project, track: drag.originalTrack, x: 0)
            XCTAssertEqual(project, original)
        }
        let lane = try XCTUnwrap(project.locate(audio.id)).track
        project.tracks[lane].locked = true
        let locked = project
        XCTAssertThrowsError(try TimelineDrag.trimOneEdge(in: &project, clip: first, start: true, to: scale.rate.frame))
        XCTAssertEqual(project, locked)
    }

    private func place(_ project: Project, anchor: Clip, ids: [UUID], copying: Bool = false,
                       offset: Int64, row: Int) throws -> TimelinePlacement.Landing {
        let rate = project.settings.frameRate
        let scale = TimelineScale(rate: rate, duration: project.duration, pointsPerSecond: 1000)
        var drag = try XCTUnwrap(TimelineDrag(mode: .move, id: anchor.id, origin: .zero, project: project,
                                              scale: scale, playhead: .zero))
        let picked = drag.prepare(in: project, selected: project.selectionClosure(ids), playhead: .zero, beats: false)
        let rows = Array(project.videoTracks.reversed()) + project.audioTracks
        let placement = try XCTUnwrap(TimelinePlacement(drag: drag, ids: Array(picked), rows: rows, copying: copying))
        return placement.landing(drag: drag, x: scale.x(rate.time(ofFrame: offset)), row: row, rows: rows)
    }

    func testMovingSelectionUsesOnlyStationaryEdgesAndBeatsAtEveryZoom() throws {
        var (p, first, second) = try fixture()
        let rate = p.settings.frameRate
        let head = rate.time(ofFrame: 144)
        try p.setBeatGrid(BeatGrid(bpm: 120, beats: [rate.time(ofFrame: 21)]), for: first.mediaID)
        for keys in [[first.id], [first.id, second.id]] {
            let selected = p.selectionClosure(keys)
            var stationary = p
            for index in stationary.tracks.indices {
                stationary.tracks[index].clips.removeAll { selected.contains($0.id) }
            }
            for zoom: CGFloat in [4, 72, 2048] {
                let scale = TimelineScale(rate: rate, duration: p.duration, pointsPerSecond: zoom)
                for beats in [false, true] {
                    var drag = try XCTUnwrap(TimelineDrag(mode: .move, id: first.id, origin: .zero,
                                                         project: p, scale: scale, playhead: head))
                    XCTAssertEqual(drag.members(in: p, selected: selected), selected)
                    XCTAssertEqual(drag.prepare(in: p, selected: selected, playhead: head, beats: beats), Set(selected))
                    var reference = drag
                    reference.prepareCopy(snappingTo: stationary.snapPoints(extra: [head], beats: beats))
                    for frame in -5...245 {
                        let x = scale.x(rate.time(ofFrame: Int64(frame))) + 1.75
                        XCTAssertEqual(drag.target(at: x), reference.target(at: x))
                    }
                }
            }
        }
    }

    func testCopySnapsToOriginalAndGrabOutsideSelectionUsesGrabbedClipsOnly() throws {
        let (p, first, second) = try fixture()
        let scale = TimelineScale(rate: p.settings.frameRate, duration: p.duration, pointsPerSecond: 72)
        var copy = try XCTUnwrap(TimelineDrag(mode: .move, id: second.id, origin: .zero, project: p,
                                              scale: scale, playhead: .zero))
        XCTAssertEqual(copy.members(in: p, selected: p.selectionClosure([first.id])), p.selectionClosure([second.id]))
        copy.prepareCopy(snappingTo: p.snapPoints(extra: [.zero]))
        XCTAssertEqual(copy.target(at: 6), second.start)

        var plain = p
        for lane in plain.tracks.indices {
            for clip in plain.tracks[lane].clips.indices { plain.tracks[lane].clips[clip].linkID = nil }
        }
        let drag = try XCTUnwrap(TimelineDrag(mode: .move, id: second.id, origin: .zero, project: plain,
                                              scale: scale, playhead: .zero))
        XCTAssertEqual(drag.members(in: plain, selected: [first.id]), [second.id])
    }

    func testMovingIntoVacatedSlotsButNotOntoTheNextClip() throws {
        let (p, a, b) = try fixture()
        let ids = [a.id, b.id]
        XCTAssertTrue(try place(p, anchor: b, ids: ids, offset: 60, row: 1).valid)
        XCTAssertFalse(try place(p, anchor: b, ids: ids, offset: 61, row: 1).valid)
        XCTAssertFalse(try place(p, anchor: b, ids: ids, copying: true, offset: 60, row: 1).valid)
        let left = try place(p, anchor: b, ids: ids, offset: -50, row: 1)
        XCTAssertEqual(left.delta, .zero)
    }

    func testPreviewFollowsViewportWhileOffscreenPartnerCanRejectTheDrop() throws {
        let (project, first, second) = try fixture()
        let rate = project.settings.frameRate
        let scale = TimelineScale(rate: rate, duration: project.duration, pointsPerSecond: 1000)
        var drag = try XCTUnwrap(TimelineDrag(mode: .move, id: first.id, origin: .zero, project: project,
                                              scale: scale, playhead: .zero))
        let ids = project.selectionClosure([first.id, second.id])
        let members = drag.prepare(in: project, selected: ids, playhead: .zero, beats: false)
        let rows = Array(project.videoTracks.reversed()) + project.audioTracks
        let placement = try XCTUnwrap(TimelinePlacement(drag: drag, ids: Array(members), rows: rows, copying: false))
        for offset: Int64 in [60, 61] {
            let shift = rate.time(ofFrame: offset)
            let drop = placement.landing(drag: drag, x: scale.x(shift), row: 1, rows: rows)
            XCTAssertEqual(drop.valid, offset == 60)
            let a = TimeRange(start: first.start + shift, duration: first.duration)
            let b = TimeRange(start: second.start + shift, duration: second.duration)
            // The fixed playhead sits halfway across the viewport. At the cut both clips show.
            for (row, centre, expected) in [(1, a.start, [a]), (2, b.start, [a, b]), (2, b.end, [b])] {
                let bounds = CGRect(x: scale.x(centre), y: CGFloat(row) * 92 + 2, width: 180, height: 88)
                var drawn: [TimeRange] = []
                placement.preview(drop, in: bounds, scale: scale, rowHeight: 92) { span, destination in
                    XCTAssertEqual(destination, row)
                    drawn.append(span)
                }
                XCTAssertEqual(drawn, expected)
            }
        }
    }

    func testGroupedMoveFromSecondMemberPreservesAudioAndOffsets() throws {
        var (p, a, b) = try fixture()
        _ = try p.group([a.id, b.id])
        let drop = try place(p, anchor: b, ids: [a.id], offset: 30, row: 0)
        XCTAssertTrue(drop.valid)
        XCTAssertEqual(drop.videoTracks, 1)
        XCTAssertEqual(drop.audioTracks, 0)
        let ids = p.selectionClosure([b.id])
        XCTAssertEqual(ids.count, 4)
        try p.move(clips: ids, by: drop.delta, videoTracks: drop.videoTracks, audioTracks: drop.audioTracks)
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(p.videoTracks[1].clips.map(\.start), [drop.start, drop.start + a.duration])
        XCTAssertEqual(p.audioTracks[0].clips.first?.start, drop.start)
    }

    func testLockedPartnersAndWrongDestinationsRejectWholeMove() throws {
        var (p, a, b) = try fixture()
        let ids = [a.id, b.id]
        XCTAssertFalse(try place(p, anchor: a, ids: ids, offset: 20, row: -1).valid)
        XCTAssertFalse(try place(p, anchor: a, ids: ids, offset: 20, row: 2).valid)
        // The picture can fit on V2 but the linked sound would hit the next recording.
        XCTAssertFalse(try place(p, anchor: a, ids: ids, offset: 61, row: 0).valid)
        let sound = try XCTUnwrap(p.linkedSound(of: a))
        let locked = try XCTUnwrap(p.tracks.firstIndex { $0.kind == .audio })
        p.tracks[locked].locked = true
        XCTAssertFalse(try place(p, anchor: a, ids: ids, offset: 20, row: 0).valid)
        XCTAssertNil(TimelineDrag(mode: .move, id: sound.id, origin: .zero, project: p,
                                  scale: TimelineScale(rate: .ntsc30, duration: p.duration), playhead: .zero))
    }
}
