import EditorCore
import XCTest
@testable import Editor

final class TrackGapTests: XCTestCase {
    private func t(_ seconds: Double) -> Time { Time(seconds: seconds) }

    @MainActor
    private func withModel(_ project: Project, check: (EditorModel) throws -> Void) rethrows {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = EditorModel(project: project, store: ProjectStore(root: root))
        defer {
            model.close()
            model.versionKeeper.flush()
            try? FileManager.default.removeItem(at: root)
        }
        try check(model)
    }

    private func spacedClips() throws -> Project {
        var project = Project(name: "Interview")
        project.settings.frameRate = .fps30
        let media = MediaItem(name: "Camera", kind: .video, fileName: "take.mov", duration: t(2),
                              width: 1280, height: 720, frameRate: .fps30, hasAudio: true)
        project.media = [media]
        let track = project.videoTracks[0].id
        for start in [1.0, 4, 8] { try project.insert(media: media.id, inTrack: track, at: t(start)) }
        return project
    }

    @MainActor
    func testClosingFromAudioMovesLinkedVideoInOneUndoStep() throws {
        let project = try spacedClips()
        let track = project.audioTracks[0]
        withModel(project) { model in
            model.selection = track.clips[1].id
            XCTAssertEqual(track.timelineGapCount, 3)
            XCTAssertEqual(model.closeGaps(on: track.id), 3)
            let starts = [t(0), t(2), t(4)]
            XCTAssertEqual(model.project.videoTracks[0].clips.map(\.start), starts)
            XCTAssertEqual(model.project.audioTracks[0].clips.map(\.start), starts)
            XCTAssertEqual(model.selection, track.clips[1].id)
            XCTAssertEqual(model.undoName, "Close gaps on \(track.name)")
            XCTAssertEqual(model.closeGaps(on: track.id), 0)
            model.undo()
            XCTAssertEqual(model.project, project)
            XCTAssertFalse(model.canUndo)
            model.redo()
            XCTAssertEqual(model.project.audioTracks[0].timelineGapCount, 0)
        }
    }

    @MainActor
    func testBlockedGapIsReportedWithoutMovingOverMusic() throws {
        var project = try spacedClips()
        let music = MediaItem(name: "Music", kind: .audio, fileName: "music.wav", duration: t(1), hasAudio: true)
        project.media.append(music)
        let audio = project.audioTracks[0].id
        try project.insert(media: music.id, inTrack: audio, at: .zero, mode: .overwrite)
        let video = project.videoTracks[0].id
        withModel(project) { model in
            XCTAssertEqual(model.closeGaps(on: video), 2)
            XCTAssertEqual(model.project.videoTracks[0].clips.map(\.start), [t(1), t(3), t(5)])
            XCTAssertEqual(model.project.audioTracks[0].clips.first?.start, .zero)
            XCTAssertTrue(model.message?.contains("2 of 3") == true)
            model.undo()
            XCTAssertEqual(model.project, project)
        }
    }

    @MainActor
    func testLockedLinkedTrackPreventsEditsAndUndoEntries() throws {
        var project = try spacedClips()
        let audio = try XCTUnwrap(project.tracks.firstIndex { $0.kind == .audio })
        project.tracks[audio].locked = true
        withModel(project) { model in
            for track in project.tracks {
                XCTAssertEqual(model.closeGaps(on: track.id), 0)
                XCTAssertTrue(model.message?.contains("locked") == true)
            }
            XCTAssertEqual(model.project, project)
            XCTAssertFalse(model.canUndo)
        }
    }
}
