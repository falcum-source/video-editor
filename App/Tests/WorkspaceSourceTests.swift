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
}
