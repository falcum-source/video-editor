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
}
