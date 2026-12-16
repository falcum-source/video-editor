import EditorCore
import XCTest
@testable import Editor

final class TimelineDragSessionTests: XCTestCase {
    @MainActor
    func testLateReleaseCannotEndANewerEditOrMoveThePlayhead() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var project = Project(name: "Drag")
        let item = MediaItem(name: "Audio", kind: .audio, fileName: "mic.wav", duration: Time(seconds: 3))
        project.media = [item]
        let track = project.audioTracks[0].id
        let clip = try project.insert(media: item.id, inTrack: track, at: .zero)
        _ = try project.insert(media: item.id, inTrack: track, at: clip.end)
        let model = EditorModel(project: project, store: ProjectStore(root: root), exportOnly: true)
        defer {
            model.release()
            try? FileManager.default.removeItem(at: root)
        }

        // The adjacent recording blocks a small move. The nearest gap is the
        // original one. No seek or undo should be requested for that release.
        let blocked = try XCTUnwrap(TimelineDragSession(model))
        XCTAssertTrue(model.edit("Move") {
            _ = try $0.moveGrouped(clip.id, toTrack: track, start: Time(seconds: 1))
        })
        XCTAssertFalse(blocked.finish(model, action: "Move"))
        XCTAssertNil(model.undoName)
        XCTAssertEqual(model.project, project)

        let first = try XCTUnwrap(TimelineDragSession(model))
        XCTAssertTrue(model.edit("Trim") { try $0.trimStart(clip.id, to: Time(seconds: 1)) })
        model.undo()
        let second = try XCTUnwrap(TimelineDragSession(model))
        XCTAssertTrue(model.edit("Trim") { try $0.trimStart(clip.id, to: Time(seconds: 2)) })
        XCTAssertFalse(first.accepts(model))
        XCTAssertFalse(first.finish(model, action: nil))
        XCTAssertFalse(first.finish(model, action: "Move"))
        XCTAssertTrue(second.accepts(model))
        XCTAssertTrue(second.finish(model, action: "Trim"))
        XCTAssertEqual(model.undoName, "Trim")
        model.undo()
        XCTAssertNil(model.undoName)
        XCTAssertEqual(model.project, project)
    }

    @MainActor
    func testInterruptedNestedMoveRestoresBothTimelines() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var project = Project(name: "Nested")
        let item = MediaItem(name: "Picture", kind: .video, fileName: "source.mov", duration: Time(seconds: 3))
        project.media = [item]
        let clip = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        let compound = try project.nest(clipIDs: [clip.id])
        let model = EditorModel(project: project, store: ProjectStore(root: root), exportOnly: true)
        defer {
            model.release()
            try? FileManager.default.removeItem(at: root)
        }
        XCTAssertTrue(model.openSequence(compound))
        let before = model.project
        let track = try XCTUnwrap(before.videoTracks.first)
        let inner = try XCTUnwrap(track.clips.first)
        let session = try XCTUnwrap(TimelineDragSession(model))
        XCTAssertFalse(model.closeSequence())
        XCTAssertTrue(model.edit("Move") { _ = try $0.move(inner.id, toTrack: track.id, start: Time(seconds: 5)) })
        XCTAssertGreaterThan(model.project.duration, before.duration)
        XCTAssertFalse(session.finish(model, action: nil))
        XCTAssertFalse(model.isDragging)
        XCTAssertNil(model.undoName)
        XCTAssertEqual(model.project, before)
        XCTAssertTrue(model.closeSequence())
        XCTAssertEqual(model.project, project)
    }
}
