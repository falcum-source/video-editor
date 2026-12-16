import EditorCore
import XCTest
@testable import Editor

final class WorkspaceSourceTests: XCTestCase {
    private let rate = FrameRate.ntsc30
    private let asset = NSObject()
    private func fixture() -> Project {
        var p = Project(name: "Source", settings: ProjectSettings(frameRate: rate))
        p.media = [MediaItem(name: "Camera", kind: .video, fileName: "source.mov",
                             duration: rate.time(ofFrame: 90), width: 640, height: 360, frameRate: rate)]
        return p
    }

    private func open(_ project: Project, id: UUID? = nil) throws -> WorkspaceSourceRange {
        try XCTUnwrap(WorkspaceSourceRange(item: id ?? project.media[0].id, project: project, path: [],
                                          asset: ObjectIdentifier(asset),
                                          targets: SourceEditTargets(video: project.videoTracks[0].id)))
    }

    func testOutIncludesDisplayedFrameAndInsertPreservesSavedRange() throws {
        var p = fixture()
        var range = try open(p)
        range.seek(24)
        range.markIn()
        range.seek(28)
        range.markOut()
        XCTAssertEqual(range.span.duration, rate.time(ofFrame: 5))
        try SourceEditTargets.save(range.span, mediaID: range.media, in: &p)
        var saved = try open(p)
        XCTAssertTrue(saved.saved)
        saved.seek(0)
        saved.markOut()
        XCTAssertEqual(saved.span.duration, rate.frame)
        let clips = try p.sourceEdit(item: saved.item, marks: saved.span, mode: .insert,
                                     at: .zero, videoTrack: saved.targets.video, audioTrack: nil)
        XCTAssertEqual(clips.first?.duration, rate.frame)
        XCTAssertEqual(p.sourceRange(of: range.media), range.span)
        XCTAssertTrue(saved.matches(p, path: [], asset: ObjectIdentifier(asset)))
    }

    func testSubclipClampsScrubAndRejectsRangeChanges() throws {
        var p = fixture()
        let id = p.media[0].id
        let span = TimeRange(start: rate.time(ofFrame: 10), end: rate.time(ofFrame: 20))
        try SourceEditTargets.save(span, mediaID: id, in: &p)
        let sub = try p.makeSubclip(of: id)
        var draft = try open(p, id: sub)
        draft.seek(-1)
        XCTAssertEqual(draft.cursor, 10)
        draft.seek(100)
        XCTAssertEqual(draft.cursor, 19)
        XCTAssertEqual(draft.span, span)
        try p.setSubclipRange(sub, TimeRange(start: .zero, end: span.end))
        XCTAssertFalse(draft.matches(p, path: [], asset: ObjectIdentifier(asset)))
    }

    func testStaleFileSequenceAssetAndMarksCannotReuseDraft() throws {
        var p = fixture()
        let draft = try open(p)
        let current = ObjectIdentifier(asset)
        XCTAssertFalse(draft.matches(p, path: [UUID()], asset: current))
        XCTAssertFalse(draft.matches(p, path: [], asset: ObjectIdentifier(self)))
        try p.setSourceIn(draft.media, rate.time(ofFrame: 10))
        XCTAssertFalse(draft.matches(p, path: [], asset: current))
        p.clearSourceMarks(draft.media)
        XCTAssertTrue(draft.matches(p, path: [], asset: current))
        p.media[0].fileName = "replacement.mov"
        XCTAssertFalse(draft.matches(p, path: [], asset: current))
        p.media = []
        XCTAssertFalse(draft.matches(p, path: [], asset: current))
    }

    func testPlaybackClampsToInclusiveOutAndRestartsAtIn() throws {
        let media = fixture().media[0]
        let marks = TimeRange(start: rate.time(ofFrame: 10), end: rate.time(ofFrame: 20))
        for cursor in [-1, 9, 10, 14, 18, 19, 20, 100] as [Int64] {
            let plan = try WorkspaceSourcePlan(media: media, rate: rate, marks: marks, cursor: cursor,
                                               stream: nil, trackIDs: [], censored: false)
            let start = (10..<19).contains(cursor) ? cursor : 10
            XCTAssertEqual(plan.range.start, rate.time(ofFrame: start))
            XCTAssertEqual(plan.range.end, marks.end)
            XCTAssertEqual(plan.frame(elapsed: .zero), start)
            XCTAssertEqual(plan.frame(elapsed: rate.frame), start + 1)
            XCTAssertEqual(plan.frame(elapsed: plan.range.duration), 19)
            XCTAssertEqual(plan.frame(elapsed: media.duration), 19)
        }
        let single = try WorkspaceSourcePlan(media: media, rate: rate,
            marks: TimeRange(start: marks.start, duration: rate.frame), cursor: 10,
            stream: nil, trackIDs: [], censored: false)
        XCTAssertEqual(single.frame(elapsed: rate.frame), 10)
        XCTAssertThrowsError(try WorkspaceSourcePlan(media: media, rate: rate,
            marks: TimeRange(start: media.duration, duration: rate.frame), cursor: 0,
            stream: nil, trackIDs: [], censored: false))
    }

    func testListenNeverSubstitutesAnotherMicOrPlaysCensoredRecordingAudio() throws {
        var p = fixture()
        p.media[0].audioStreams = [MediaAudioStream(index: 0, trackID: 5), MediaAudioStream(index: 1, trackID: 8)]
        let draft = try open(p)
        func play(_ stream: Int?, actual: [Int] = [5, 8], censored: Bool = false) throws -> WorkspaceSourcePlan {
            try WorkspaceSourcePlan(media: p.media[0], rate: rate, marks: draft.span, cursor: 0,
                                    stream: stream, trackIDs: actual, censored: censored)
        }
        XCTAssertEqual(try play(1).stream, 1)
        XCTAssertEqual(try play(1).trackID, 8)
        XCTAssertNil(try play(nil, censored: true).stream)
        XCTAssertThrowsError(try play(1, censored: true))
        XCTAssertThrowsError(try play(1, actual: [8, 5]))
        XCTAssertThrowsError(try play(1, actual: [5]))
        XCTAssertThrowsError(try play(1, actual: [8, 8]))
        XCTAssertThrowsError(try play(2))
        p.media[0].audioStreams?[1].trackID = 0
        XCTAssertThrowsError(try play(1))
        XCTAssertFalse(draft.matches(p, path: [], asset: ObjectIdentifier(asset)))
    }

    func testLegacySongRequiresExactlyOneKnownPhysicalTrack() throws {
        let song = MediaItem(name: "Song", kind: .audio, fileName: "song.m4a", duration: rate.time(ofFrame: 90))
        func play(_ stream: Int?, _ ids: [Int]) throws -> WorkspaceSourcePlan {
            try WorkspaceSourcePlan(media: song, rate: rate, marks: TimeRange(start: .zero, duration: song.duration),
                                    cursor: 0, stream: stream, trackIDs: ids, censored: false)
        }
        XCTAssertEqual(try play(0, [17]).stream, 0)
        XCTAssertThrowsError(try play(nil, [17]))
        XCTAssertThrowsError(try play(0, [0]))
        XCTAssertThrowsError(try play(0, [17, 19]))
    }

    func testLongRecordingAndNestedTargetsUseTheSameMarkedSourceFrames() throws {
        for rate in FrameRate.standard {
            let id = ObjectIdentifier(asset)
            var project = Project(name: "Interview", settings: ProjectSettings(frameRate: rate))
            let duration = Time(seconds: 3 * 3600)
            let original = MediaItem(name: "Camera", kind: .video, fileName: "camera.mov", duration: duration,
                                     width: 640, height: 360, frameRate: rate)
            project.media = [original]
            let sequence = try project.newSequence(name: "Pull selects")
            var nested = try XCTUnwrap(project.focused(on: sequence))
            let targets = SourceEditTargets(video: nested.videoTracks[0].id)
            var draft = try XCTUnwrap(WorkspaceSourceRange(item: original.id, project: project,
                                      path: [sequence], asset: id, targets: targets))
            let first = rate.frameIndex(at: Time(seconds: 8_700))
            draft.seek(first)
            draft.markIn()
            draft.seek(first + 1)
            draft.markOut()
            try SourceEditTargets.save(draft.span, mediaID: original.id, in: &project)
            let saved = try XCTUnwrap(WorkspaceSourceRange(item: original.id, project: project,
                                      path: [sequence], asset: id, targets: targets))
            XCTAssertEqual(saved.first, first)
            XCTAssertEqual(saved.last, first + 1)
            XCTAssertTrue(saved.saved)
            XCTAssertFalse(saved.matches(project, path: [], asset: id))
            XCTAssertNotNil(saved.targets.warning(in: project, mediaID: original.id))
            nested = try XCTUnwrap(project.focused(on: sequence))
            XCTAssertNil(saved.targets.warning(in: nested, mediaID: original.id))
            let plan = try WorkspaceSourcePlan(media: original, rate: rate, marks: saved.span,
                                               cursor: first, stream: nil, trackIDs: [], censored: false)
            XCTAssertEqual(plan.frame(elapsed: .zero), first)
            XCTAssertEqual(plan.frame(elapsed: rate.frame), first + 1)
            XCTAssertEqual(plan.frame(elapsed: plan.range.duration), first + 1)
            let placed = try nested.sourceEdit(item: original.id, marks: saved.span, mode: .overwrite, at: .zero,
                                               videoTrack: saved.targets.video, audioTrack: nil)
            XCTAssertEqual(placed.first?.sourceStart, saved.span.start)
            XCTAssertEqual(placed.first?.duration, saved.span.duration)
            project.absorb(nested)
            XCTAssertTrue(project.videoTracks[0].clips.isEmpty)
            XCTAssertEqual(project.sourceRange(of: original.id), saved.span)
        }
    }

    func testFirstVideoKeepsTheTrimAndPlayheadWhenTheProjectAdoptsItsRate() throws {
        var p = Project(name: "New", settings: ProjectSettings(frameRate: .fps30))
        let movie = MediaItem(name: "Camera", kind: .video, fileName: "camera.mov",
                              duration: Time(seconds: 4), width: 640, height: 360, frameRate: .fps60)
        p.media = [movie]
        var draft = try open(p)
        draft.seek(41)
        draft.markIn()
        draft.seek(70)
        draft.markOut()
        draft.seek(54)
        XCTAssertTrue(p.matchFirstVideo(movie))
        try p.sourceEdit(item: movie.id, marks: draft.span, mode: .insert, at: .zero,
                         videoTrack: draft.targets.video, audioTrack: nil)
        XCTAssertFalse(draft.matches(p, path: [], asset: ObjectIdentifier(asset)))
        let updated = try XCTUnwrap(draft.afterMatchingFirstVideo(in: p))
        XCTAssertTrue(updated.matches(p, path: [], asset: ObjectIdentifier(asset)))
        XCTAssertEqual(updated.span, draft.span)
        XCTAssertEqual(updated.cursor, 108)
        XCTAssertEqual(updated.targets.video, draft.targets.video)
        XCTAssertNil(p.sourceMarks(of: movie.id))
        p.media[0].fileName = "replacement.mov"
        XCTAssertNil(draft.afterMatchingFirstVideo(in: p))
    }

    func testInspectionReadsOnlyOneDetailLevelAndKeepsTheMarkedRange() throws {
        let media = fixture()
        var draft = try open(media)
        draft.seek(11)
        draft.markIn()
        let before = draft.span
        let pixels = CGSize(width: 2160, height: 3840)
        func request(_ zoom: CGFloat?, limited: Bool = false) -> SourceStillRequest {
            SourceStillRequest(media: draft.media, asset: draft.asset, time: rate.time(ofFrame: draft.cursor),
                               pixels: pixels, inspecting: zoom != nil, limited: limited)
        }
        let detail = request(1)
        XCTAssertEqual(detail.longSide, 2048)
        XCTAssertEqual(request(nil).longSide, 640)
        XCTAssertEqual(request(4, limited: true).longSide, 640)
        for zoom in ProgramPosition.steps {
            let frame = ProgramFraming(room: CGSize(width: 133, height: 75), pixels: pixels, displayScale: 2,
                                       position: ProgramPosition(zoom: zoom))
            let moved = frame.moved(from: .zero, to: CGPoint(x: 100, y: -100))
            XCTAssertEqual(request(moved.zoom), detail)
            XCTAssertEqual(frame.picture.width / frame.picture.height, 9.0 / 16, accuracy: 0.0001)
        }
        XCTAssertEqual(draft.span, before)
        draft.seek(12)
        XCTAssertFalse(detail.sameFrame(as: request(1)))
        let replacement = NSObject()
        let stale = SourceStillRequest(media: detail.media, asset: ObjectIdentifier(replacement), time: detail.time,
                                       pixels: pixels, inspecting: true, limited: false)
        XCTAssertFalse(detail.sameFrame(as: stale))
    }
}
