import EditorCore
import XCTest
@testable import Editor

final class ColorKeyframeCommandTests: XCTestCase {
    @MainActor
    func testColorDragSourceTimesEasingAndUndo() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        let project = try await SampleMedia.makeDemoProject(in: store)
        let model = EditorModel(project: project, store: store)
        defer { model.close(); model.versionKeeper.flush() }
        await model.open()
        let clip = try XCTUnwrap(project.videoTracks.first?.clips.dropFirst().first)
        model.selection = clip.id
        let a = clip.start + Time(seconds: 0.5)
        let b = clip.start + Time(seconds: 2.5)
        model.player.seek(to: a)
        XCTAssertTrue(model.editorSetColorValue(.exposure, -1))
        XCTAssertTrue(model.editorSetColorKeyframing(.exposure, true))
        model.player.seek(to: b)
        model.beginDrag()
        for value in [0.1, 0.4, 1.0] {
            XCTAssertTrue(model.editorSetColorValue(.exposure, value))
        }
        model.endDrag("Adjust Exposure")
        func keys() -> [Keyframe] { model.selectedClip?.color.keyframes[.exposure] ?? [] }
        XCTAssertEqual(keys().map(\.time), [clip.sourceTime(at: a), clip.sourceTime(at: b)])
        XCTAssertEqual(keys().map(\.value), [-1, 1])
        XCTAssertEqual(model.undoName, "Adjust Exposure")
        model.undo()
        XCTAssertEqual(keys().map(\.value), [-1])
        model.redo()
        model.player.seek(to: a)
        XCTAssertTrue(model.editorSetColorKeyframeEasing(.exposure, .hold))
        XCTAssertEqual(keys().first?.easing, .hold)
        model.undo()
        model.player.seek(to: clip.start + Time(seconds: 1.5))
        XCTAssertTrue(model.editorSetColorKeyframing(.exposure, false))
        XCTAssertTrue(keys().isEmpty)
        XCTAssertEqual(try XCTUnwrap(model.selectedClip).color.exposure, 0, accuracy: 1e-9)
        model.undo()
        model.player.seek(to: b)
        XCTAssertTrue(model.editorRemoveColorKeyframe(.exposure))
        XCTAssertEqual(keys().map(\.value), [-1])
        model.player.seek(to: a)
        XCTAssertTrue(model.editorRemoveColorKeyframe(.exposure))
        XCTAssertNil(model.selectedClip?.color.keyframes[.exposure])
        XCTAssertEqual(model.selectedClip?.color.exposure, -1)
    }

    @MainActor
    func testReversedClipUsesItsSourceClockAndHonorsTrackLock() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var project = Project(name: "Reverse")
        let item = MediaItem(name: "Shot", kind: .video, fileName: "shot.mov", duration: Time(seconds: 4))
        project.media.append(item)
        var clip = Clip(mediaID: item.id, start: .zero, duration: Time(seconds: 1), sourceStart: Time(seconds: 1), speed: 2)
        clip.reversed = true
        let video = try XCTUnwrap(project.tracks.firstIndex { $0.kind == .video })
        project.tracks[video].clips = [clip]
        let model = EditorModel(project: project, store: ProjectStore(root: root), exportOnly: true)
        defer { model.release() }
        model.selection = clip.id
        XCTAssertTrue(model.editorSetColorKeyframing(.vibrance, true))
        XCTAssertTrue(model.editorSetColorValue(.vibrance, 0.4))
        let keys = try XCTUnwrap(model.selectedClip?.color.keyframes[.vibrance])
        XCTAssertEqual(keys.map(\.time), [Time(seconds: 3)])
        XCTAssertEqual(keys.map(\.value), [0.4])
        XCTAssertTrue(model.edit("Lock") { $0.tracks[video].locked = true })
        let locked = model.project
        XCTAssertFalse(model.editorSetColorValue(.vibrance, 0.2))
        XCTAssertFalse(model.editorSetColorKeyframeEasing(.vibrance, .easeIn))
        XCTAssertFalse(model.editorRemoveColorKeyframe(.vibrance))
        XCTAssertFalse(model.editorSetColorKeyframing(.vibrance, false))
        XCTAssertEqual(model.project, locked)
        XCTAssertEqual(model.undoName, "Lock")
    }

    @MainActor
    func testInvalidTargetsAndCancelledDragLeaveNoUndoStep() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var project = Project(name: "Colour")
        let file = MediaItem(name: "Interview", kind: .video, fileName: "clip.mov", duration: Time(seconds: 4), hasAudio: true)
        project.media.append(file)
        let clip = try project.insert(media: file.id, inTrack: project.videoTracks[0].id, at: Time(seconds: 1))
        let model = EditorModel(project: project, store: ProjectStore(root: root), exportOnly: true)
        defer { model.release() }
        model.selection = nil
        XCTAssertFalse(model.editorSetColorValue(.tint, 1))
        model.selection = try XCTUnwrap(project.linkedSound(of: clip)).id
        XCTAssertFalse(model.editorSetColorValue(.shadows, 1))
        model.selection = clip.id
        XCTAssertFalse(model.editorSetColorValue(.highlights, .nan))
        XCTAssertFalse(model.editorSetColorKeyframing(.highlights, true))
        XCTAssertFalse(model.editorSetColorKeyframeEasing(.highlights, .easeIn))
        XCTAssertFalse(model.editorRemoveColorKeyframe(.highlights))
        model.beginDrag()
        XCTAssertTrue(model.editorSetColorValue(.vignetteAmount, -2))
        XCTAssertEqual(model.selectedClip?.color.grade.vignette.amount, -1)
        model.cancelDrag()
        XCTAssertEqual(model.project, project)
        XCTAssertNil(model.undoName)
    }
}
