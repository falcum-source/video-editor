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

    func testMovingIntoVacatedSlotsButNotOntoTheNextClip() throws {
        let (p, a, b) = try fixture()
        let ids = [a.id, b.id]
        XCTAssertTrue(try place(p, anchor: b, ids: ids, offset: 60, row: 1).valid)
        XCTAssertFalse(try place(p, anchor: b, ids: ids, offset: 61, row: 1).valid)
        XCTAssertFalse(try place(p, anchor: b, ids: ids, copying: true, offset: 60, row: 1).valid)
        let left = try place(p, anchor: b, ids: ids, offset: -50, row: 1)
        XCTAssertEqual(left.delta, .zero)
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
