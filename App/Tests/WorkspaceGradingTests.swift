import EditorCore
import XCTest
@testable import Editor

final class WorkspaceGradingTests: XCTestCase {
    func testEmbeddedControlsHaveSpaceForAPinnedActionAndAFader() {
        for width: CGFloat in [44, 128, 199, 200, 208, 220, 260, 320, 330] {
            for height: CGFloat in [44, 98, 132, 133, 154, 180, 208, 320, 390] {
                let size = CGSize(width: width, height: height)
                XCTAssertFalse(WorkspaceInspector.inline(size: size, accessibility: true))
                let inline = WorkspaceInspector.inline(size: size, accessibility: false)
                XCTAssertEqual(inline, width >= 200 && height >= 133)
                if inline {
                    XCTAssertGreaterThanOrEqual(height - 45, 88)
                    XCTAssertGreaterThanOrEqual(width - 20 - 50, 120)
                }
            }
        }
    }

    func testGradingFollowsVideoSelectionAndLockWhileMixingRemainsAvailable() throws {
        var project = Project(name: "Studio")
        let file = MediaItem(name: "Interview", kind: .video, fileName: "interview.mov", duration: Time(seconds: 8),
                             width: 1920, height: 1080, frameRate: .fps30, hasAudio: true)
        project.media = [file]
        let track = try XCTUnwrap(project.videoTracks.first)
        let video = try project.insert(media: file.id, inTrack: track.id, at: .zero)
        let sound = try XCTUnwrap(project.audioTracks.flatMap(\.clips).first)
        XCTAssertEqual(WorkspaceInspector.target(in: project, selection: nil), .selectVideo)
        XCTAssertEqual(WorkspaceInspector.target(in: project, selection: UUID()), .selectVideo)
        XCTAssertEqual(WorkspaceInspector.target(in: project, selection: sound.id), .selectVideo)
        XCTAssertEqual(WorkspaceInspector.target(in: project, selection: video.id), .clip(video))
        let index = try XCTUnwrap(project.locate(video.id)?.track)
        project.tracks[index].locked = true
        XCTAssertEqual(WorkspaceInspector.target(in: project, selection: video.id), .locked)
        XCTAssertEqual(WorkspaceInspector.strip(.track(track.id), in: project), .track(track.id))
        try project.setTrackPan(track.id, to: 0.5)
        XCTAssertEqual(project.track(track.id)?.pan, 0.5)
    }

    func testRemovedChannelsFallBackToMaster() throws {
        var project = Project(name: "Mixer")
        let bus = project.addSubmix()
        XCTAssertEqual(WorkspaceInspector.strip(.submix(bus.id), in: project), .submix(bus.id))
        try project.removeSubmix(bus.id)
        XCTAssertEqual(WorkspaceInspector.strip(.submix(bus.id), in: project), .master)
        XCTAssertEqual(WorkspaceInspector.strip(.track(UUID()), in: project), .master)
        XCTAssertEqual(WorkspaceInspector.strip(.master, in: project), .master)
    }
}
