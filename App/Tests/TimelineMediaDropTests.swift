import EditorCore
import XCTest
@testable import Editor

final class TimelineMediaDropTests: XCTestCase {
    private let film = MediaItem(name: "Interview", kind: .video, fileName: "test.mov",
                                 duration: Time(seconds: 3), hasAudio: true)

    func testRulerUsesFreeVideoTrackAndExplicitRowKeepsItsNearestGapWithLinkedAudio() throws {
        var cut = Project(name: "Drop")
        cut.media = [film]
        let first = cut.videoTracks[0].id
        let second = cut.addTrack(.video)
        _ = try cut.insert(media: film.id, inTrack: first, at: .zero)
        let plan = try XCTUnwrap(TimelineMediaDrop(project: cut, item: film.id, media: film))
        let point = Time(seconds: 1)
        let ruler = try XCTUnwrap(plan.landing(at: point, track: nil))
        XCTAssertEqual(ruler.track, second)
        XCTAssertEqual(ruler.start, point)
        let explicit = try XCTUnwrap(plan.landing(at: point, track: first))
        XCTAssertEqual(explicit.track, first)
        XCTAssertEqual(explicit.start, film.duration)
        XCTAssertNil(plan.landing(at: point, track: cut.audioTracks[0].id))
        var history = History(cut)
        try history.perform("Add clip") { project in
            let added = try project.insert(item: film.id, inTrack: ruler.track, at: ruler.start)
            XCTAssertEqual(added.start, point)
            XCTAssertEqual(project.track(second)?.clips.first?.id, added.id)
            XCTAssertEqual(project.audioTracks.count, 2)
            let sound = try XCTUnwrap(project.audioTracks.last?.clips.first)
            XCTAssertEqual(sound.linkID, added.linkID)
            XCTAssertEqual(sound.range, added.range)
            XCTAssertEqual(project.audioTracks.first?.clips, cut.audioTracks.first?.clips)
        }
        history.undo()
        XCTAssertEqual(history.project, cut)
        XCTAssertFalse(history.canUndo)
    }

    func testAudioSnapsIndependentlyAndFirstVideoUsesItsFrameRate() throws {
        var cut = Project(name: "First")
        var first = film
        first.frameRate = .ntsc60
        let sound = MediaItem(name: "Mic", kind: .audio, fileName: "Mic.wav", duration: Time(seconds: 1), hasAudio: true)
        cut.media = [first, sound]
        let picture = try XCTUnwrap(TimelineMediaDrop(project: cut, item: first.id, media: first))
        XCTAssertEqual(picture.rate, .ntsc60)
        cut.matchFirstVideo(first)
        let added = try cut.insert(item: first.id, inTrack: cut.videoTracks[0].id, at: .zero)
        XCTAssertEqual(added.duration, picture.duration)
        let mic = cut.addTrack(.audio)
        let plan = try XCTUnwrap(TimelineMediaDrop(project: cut, item: sound.id, media: sound))
        let requested = FrameRate.ntsc60.time(ofFrame: 11)
        XCTAssertNil(plan.landing(at: requested, track: cut.videoTracks[0].id))
        XCTAssertEqual(plan.landing(at: requested, track: nil)?.track, mic)
        XCTAssertEqual(plan.landing(at: requested, track: mic)?.start, requested)
        let occupied = try XCTUnwrap(plan.landing(at: requested, track: cut.audioTracks[0].id))
        XCTAssertEqual(occupied.start, added.end)
        let placed = try cut.insert(item: sound.id, inTrack: occupied.track, at: requested)
        XCTAssertEqual(placed.start, occupied.start)
    }

    func testHiddenLockedAndRecursiveSequenceDropsAreUnavailable() throws {
        var cut = Project(name: "Tracks")
        cut.media = [film]
        let hidden = cut.videoTracks[0].id
        let locked = cut.addTrack(.video)
        cut.tracks[0].hidden = true
        cut.tracks[1].locked = true
        XCTAssertNil(TimelineMediaDrop(project: cut, item: film.id, media: film))
        let open = cut.addTrack(.video)
        let plan = try XCTUnwrap(TimelineMediaDrop(project: cut, item: film.id, media: film))
        XCTAssertNil(plan.landing(at: .zero, track: hidden))
        XCTAssertNil(plan.landing(at: .zero, track: locked))
        XCTAssertEqual(plan.landing(at: .zero, track: nil)?.track, open)
        let placed = try cut.insert(item: film.id, inTrack: open, at: .zero)
        _ = try cut.nest(clipIDs: [placed.id], name: "Scene")
        let scene = try XCTUnwrap(cut.media.first { $0.kind == .sequence })
        let inside = try XCTUnwrap(cut.focused(on: scene.id))
        XCTAssertNil(TimelineMediaDrop(project: inside, item: scene.id, media: scene))
        XCTAssertNotNil(TimelineMediaDrop(project: inside, item: film.id, media: film))
    }

    func testSubclipNearestStartsMatchEngineAcrossGapsAndTies() throws {
        var cut = Project(name: "Takes")
        cut.media = [film]
        let track = cut.videoTracks[0].id
        for frame in [60, 210, 310, 500] {
            _ = try cut.insert(media: film.id, inTrack: track, at: cut.settings.frameRate.time(ofFrame: Int64(frame)))
        }
        let id = try cut.makeSubclip(of: film.id, range: TimeRange(start: Time(seconds: 1), duration: Time(seconds: 1)))
        let plan = try XCTUnwrap(TimelineMediaDrop(project: cut, item: id, media: film))
        XCTAssertEqual(plan.duration, Time(seconds: 1))
        for frame in 0...650 {
            let point = cut.settings.frameRate.time(ofFrame: Int64(frame))
            let actual = plan.landing(at: point, track: track)
            XCTAssertEqual(actual?.start, cut.nearestFreeStart(inTrack: track, duration: plan.duration, desired: point))
        }
    }

    func testStationaryPointerMovesWithBothScrollOffsetsAndShowsClippedFootprint() throws {
        let viewport = CGRect(x: 96, y: 44, width: 800, height: 180)
        let scale = TimelineScale(rate: .fps30, duration: Time(seconds: 50), pointsPerSecond: 120)
        let pointer = CGPoint(x: 556, y: 90)
        func hit(_ offset: CGPoint) throws -> TimelineDropTarget {
            try XCTUnwrap(TimelineDropTarget(point: pointer, viewport: viewport, offset: offset,
                                             rowHeight: 70, rows: 6, scale: scale))
        }
        let first = try hit(.zero)
        XCTAssertEqual(first.time, Time(seconds: 0.5))
        XCTAssertEqual(first.row, 0)
        let offset = CGPoint(x: 1200, y: 110)
        let scrolled = try hit(offset)
        XCTAssertEqual(scrolled.time, Time(seconds: 10.5))
        XCTAssertEqual(scrolled.row, 2)
        let landing = TimelineMediaDrop.Landing(track: UUID(), start: scrolled.time)
        let guide = TimelineDropTarget(landing: landing, duration: film.duration, row: 2, viewport: viewport,
                                       offset: offset, rowHeight: 70, scale: scale)
        XCTAssertEqual(guide.x, pointer.x)
        XCTAssertEqual(guide.band, CGRect(x: 556, y: 76, width: 340, height: 66))
        let outside = TimelineDropTarget(landing: .init(track: UUID(), start: .zero), duration: film.duration,
                                         row: 2, viewport: viewport, offset: offset, rowHeight: 70, scale: scale)
        XCTAssertEqual(outside.band, .zero)
        XCTAssertLessThan(outside.x, viewport.minX)
    }

    @MainActor
    func testProviderKeepsOnlyTheCurrentWindowDragResolvable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var cut = try store.create(name: "Studio")
        cut.media = [film]
        try store.save(cut)
        let model = EditorModel(project: cut, store: store)
        defer { model.release() }
        let zoom = TimelineZoom()
        let first = ProjectItemTransfer.provider(model: model, item: film.id, source: film, zoom: zoom)
        let old = try XCTUnwrap(zoom.projectDrag)
        XCTAssertTrue(old.owner === model)
        XCTAssertEqual(ProjectItemTransfer.kind(types: first.registeredTypeIdentifiers, session: old.token), .video)
        XCTAssertFalse(first.registeredTypeIdentifiers.joined().contains(film.id.uuidString.lowercased()))
        let second = ProjectItemTransfer.provider(model: model, item: film.id, source: film, zoom: zoom)
        let active = try XCTUnwrap(zoom.projectDrag)
        XCTAssertNil(ProjectItemTransfer.kind(types: first.registeredTypeIdentifiers, session: active.token))
        XCTAssertEqual(ProjectItemTransfer.kind(types: second.registeredTypeIdentifiers, session: active.token), .video)
        XCTAssertNil(TimelineZoom().projectDrag)
    }
}
