import EditorCore
import XCTest
@testable import Editor

final class SequenceCommandTests: XCTestCase {
    @MainActor
    func testUndoOpenEmptySequenceRestoresMainPlayhead() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var project = Project(name: "Main")
        let track = try XCTUnwrap(project.videoTracks.first?.id)
        let title = try project.insertTitle(TitleContent(), inTrack: track, at: .zero)
        let model = EditorModel(project: project, store: ProjectStore(root: root))
        defer { model.close(); model.versionKeeper.flush() }
        await model.open()
        let time = Time(seconds: 1)
        model.player.seek(to: time)
        model.selection = title.id
        XCTAssertEqual(model.player.time, time)
        let id = try XCTUnwrap(model.newSequence(name: "  Opening  "))
        XCTAssertEqual(model.timelinePath, [id])
        XCTAssertEqual(model.timelineNames, ["Main", "Opening"])
        XCTAssertNil(model.selection)
        XCTAssertTrue(model.project.isEmpty)
        XCTAssertEqual(model.project.tracks.map(\.kind), [.video, .audio])
        XCTAssertEqual(model.player.duration, .zero)
        XCTAssertEqual(model.player.time, .zero)
        XCTAssertEqual(model.undoName, "New sequence")
        XCTAssertTrue(model.addTitle())
        XCTAssertGreaterThan(model.player.duration, .zero)
        XCTAssertEqual(model.rootProject.tracks, project.tracks)
        model.undo()
        XCTAssertEqual(model.timelinePath, [id])
        XCTAssertTrue(model.project.isEmpty)
        model.undo()
        XCTAssertTrue(model.timelinePath.isEmpty)
        XCTAssertTrue(model.timelineTimes.isEmpty)
        XCTAssertNil(model.project.mediaItem(id))
        XCTAssertEqual(model.player.time, time)
        XCTAssertFalse(model.canUndo)
        model.redo()
        XCTAssertTrue(model.timelinePath.isEmpty)
        XCTAssertTrue(model.openSequence(id))
        XCTAssertTrue(model.project.isEmpty)
        XCTAssertTrue(model.closeSequence())
        XCTAssertEqual(model.player.time, time)
    }

    @MainActor
    func testDuplicateStaysInBinAndUndoesIndependently() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = EditorModel(project: Project(name: "Main"), store: ProjectStore(root: root), exportOnly: true)
        defer { model.release() }
        let id = try XCTUnwrap(model.newSequence())
        XCTAssertTrue(model.addTitle())
        let original = try XCTUnwrap(model.selection)
        XCTAssertNil(model.newSequence())
        XCTAssertNil(model.duplicateSequence(id))
        XCTAssertTrue(model.closeSequence())
        let before = model.rootProject
        model.beginDrag()
        XCTAssertNil(model.newSequence())
        XCTAssertNil(model.duplicateSequence(id))
        model.cancelDrag()
        XCTAssertNil(model.duplicateSequence(UUID()))
        XCTAssertEqual(model.rootProject, before)
        let copy = try XCTUnwrap(model.duplicateSequence(id))
        XCTAssertTrue(model.timelinePath.isEmpty)
        XCTAssertEqual(model.undoName, "Duplicate sequence")
        XCTAssertEqual(model.project.mediaItem(copy)?.name, "Sequence 1 copy")
        XCTAssertTrue(model.openSequence(copy))
        let cloned = try XCTUnwrap(model.project.videoTracks.flatMap(\.clips).first)
        XCTAssertNotEqual(cloned.id, original)
        XCTAssertTrue(model.rootProject.problems().isEmpty)
        model.undo()
        XCTAssertTrue(model.timelinePath.isEmpty)
        XCTAssertEqual(model.rootProject, before)
        model.redo()
        XCTAssertTrue(model.openSequence(copy))
        XCTAssertNotNil(model.project.clip(cloned.id))
    }
}
