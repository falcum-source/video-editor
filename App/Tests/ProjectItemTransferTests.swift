import EditorCore
import XCTest
@testable import Editor

final class ProjectItemTransferTests: XCTestCase {
    func testOnlyOneMatchingWindowCanReceiveAProjectItem() {
        let session = UUID()
        let audio = ProjectItemTransfer.type(session: session, kind: .audio)
        let video = ProjectItemTransfer.type(session: session, kind: .video)
        XCTAssertTrue(ProjectItemTransfer.isProjectType(video))
        XCTAssertFalse(ProjectItemTransfer.isProjectType("public.movie"))
        XCTAssertEqual(ProjectItemTransfer.kind(types: [audio], session: session), .audio)
        XCTAssertEqual(ProjectItemTransfer.kind(types: [video], session: session), .video)
        XCTAssertNil(ProjectItemTransfer.kind(types: [video], session: UUID()))
        XCTAssertNil(ProjectItemTransfer.kind(types: [audio, video], session: session))
    }

    func testLockedOrIncompatibleDestinationRejectsTheDrag() {
        var track = Project(name: "Drag").videoTracks[0]
        XCTAssertTrue(ProjectItemTransfer.accepts(nil, kind: .video))
        XCTAssertTrue(ProjectItemTransfer.accepts(track, kind: .video))
        XCTAssertFalse(ProjectItemTransfer.accepts(track, kind: .audio))
        track.locked = true
        XCTAssertFalse(ProjectItemTransfer.accepts(track, kind: .video))
    }

    func testSubclipDropUsesItsRangeAndRejectsStaleProjectOrSequence() throws {
        var project = Project(name: "Drag")
        let media = MediaItem(name: "Room", kind: .audio, fileName: "interview.wav",
                              duration: Time(seconds: 10), hasAudio: true)
        project.media = [media]
        let range = TimeRange(start: Time(seconds: 2), duration: Time(seconds: 3))
        let id = try project.makeSubclip(of: media.id, range: range)
        let request = ProjectItemTransfer.Source(project: project, path: [], item: id, media: media.id)
        let missing = ProjectItemTransfer.Source(project: project, path: [], item: UUID(), media: media.id)
        XCTAssertNil(missing.resolve(in: project, path: []))
        XCTAssertNil(request.resolve(in: project, path: [UUID()]))
        let handle = try XCTUnwrap(request.resolve(in: project, path: []))
        let clip = try project.insert(item: handle, inTrack: project.audioTracks[0].id, at: Time(seconds: 1))
        XCTAssertEqual(clip.sourceStart, range.start)
        XCTAssertEqual(clip.duration, range.duration)
        XCTAssertNil(request.resolve(in: project, path: []))
    }
}
