import EditorCore
import XCTest
@testable import Editor

final class AutoReframeEngineTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    @MainActor
    private func fixture() throws -> (EditorModel, UUID) {
        var project = Project(name: "Portrait", settings: ProjectSettings(width: 1080, height: 1920))
        let item = MediaItem(name: "Guest", kind: .video, fileName: "guest.mov",
                             duration: Time(seconds: 4), width: 1920, height: 1080)
        project.media = [item]
        let clip = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        try project.adjust(clip.id) { $0.transform.scale = 1.25 }
        try project.setKeyframe(.scale, of: clip.id, at: .zero, value: 1.25)
        try project.setKeyframe(.scale, of: clip.id, at: Time(seconds: 1), value: 1.5)
        // Undoing a media relink requires an editable project whose
        // saved source is still ours. An export-only reader cannot own it.
        let store = ProjectStore(root: root)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        model.selection = clip.id
        return (model, clip.id)
    }

    private func sample(_ second: Double, width: Double = 0.2, height: Double = 0.25) -> TrackSample {
        TrackSample(time: Time(seconds: second), box: PictureBox(centerX: 0.1, centerY: 0, width: width, height: height))
    }

    @MainActor
    func testMissingGeometryDoesNotEraseKeysAndPositionOnlyRetainsScale() throws {
        let (model, id) = try fixture()
        defer { model.release() }
        let before = model.project
        let target = try XCTUnwrap(model.reframeTarget(id))
        XCTAssertEqual(target.clip.keyframes.scale.count, 2)
        let point = sample(0, width: 0, height: 0)
        for samples in [[], [point], [sample(0, width: 0)], [sample(0, height: -1)], [sample(5)]] {
            XCTAssertThrowsError(try ReframePlan(in: before, id: id, found: TrackedPath(samples), smoothness: 50, zoom: 0.5))
            XCTAssertEqual(model.project, before)
            XCTAssertFalse(model.canUndo)
        }
        let plan = try ReframePlan(in: before, id: id, found: TrackedPath([point]), smoothness: 50, zoom: nil)
        XCTAssertTrue(model.applyReframe(plan, to: target))
        let changed = try XCTUnwrap(model.project.clip(id))
        XCTAssertEqual(changed.transform.fit, .fill)
        XCTAssertLessThan(changed.transform.x, 0)
        XCTAssertEqual(changed.transform.scale, target.clip.transform.scale)
        XCTAssertEqual(changed.keyframes.scale, target.clip.keyframes.scale)
    }

    @MainActor
    func testZoomUsesOnlyMeasuredSizesAndUndoesPositionAndScaleTogether() throws {
        let (model, id) = try fixture()
        defer { model.release() }
        let before = model.project
        let target = try XCTUnwrap(model.reframeTarget(id))
        let path = TrackedPath([sample(0), sample(1, width: 0, height: 0), sample(2, height: 0.5)])
        let plan = try ReframePlan(in: before, id: id, found: path, smoothness: 0, zoom: 0.5)
        XCTAssertTrue(model.applyReframe(plan, to: target))
        let changed = try XCTUnwrap(model.project.clip(id))
        XCTAssertEqual(changed.keyframes.scale.map(\.value), [2, 1])
        XCTAssertLessThan(changed.transform.x, 0)
        model.undo()
        XCTAssertEqual(model.project, before)
        XCTAssertFalse(model.canUndo)
    }

    @MainActor
    func testCommandChecksTheSameSourceAndTrackAsTheInspector() throws {
        let (model, id) = try fixture()
        defer { model.release() }
        let source = try XCTUnwrap(model.reframeTarget(id))
        let action = "clip.autoReframe"
        XCTAssertTrue(model.canPerform(actionID: action))
        let location = try XCTUnwrap(model.project.locate(id))
        XCTAssertTrue(model.edit("Lock track") { $0.tracks[location.track].locked = true })
        XCTAssertFalse(model.canPerform(actionID: action))
        XCTAssertFalse(model.canPerform(actionID: action, argument: .id(id)))
        model.undo()
        XCTAssertEqual(model.selectedClip?.id, id)
        XCTAssertTrue(model.canPerform(actionID: action))
        XCTAssertTrue(model.edit("Offline") { $0.media[0].fileName = "" })
        XCTAssertNil(model.reframeTarget(id))
        XCTAssertFalse(model.canPerform(actionID: action))
        model.undo()
        XCTAssertEqual(model.selectedClip?.id, id)
        XCTAssertEqual(model.reframeTarget(id), source)
        XCTAssertTrue(model.canPerform(actionID: action))
        model.selection = nil
        XCTAssertFalse(model.canPerform(actionID: action))
        XCTAssertTrue(model.canPerform(actionID: action, argument: .id(id)))
        XCTAssertFalse(model.canPerform(actionID: action, argument: .id(UUID())))
    }

    @MainActor
    func testLockNewKeyAndReplacementInvalidatePendingResult() throws {
        let (model, id) = try fixture()
        defer { model.release() }
        let target = try XCTUnwrap(model.reframeTarget(id))
        let location = try XCTUnwrap(model.project.locate(id))
        let plan = try ReframePlan(in: model.project, id: id, found: TrackedPath([sample(0)]), smoothness: 0, zoom: 0.5)
        let changes: [(inout Project) -> Void] = [
            { $0.tracks[location.track].locked = true },
            { $0.tracks[location.track].clips[location.clip].keyframes.scale = [] },
            { $0.media[0].fileName = "replacement.mov" }
        ]
        for change in changes {
            XCTAssertTrue(model.edit("Another edit", change))
            let edited = model.project
            XCTAssertFalse(model.applyReframe(plan, to: target))
            XCTAssertEqual(model.project, edited)
            model.undo()
            XCTAssertEqual(model.reframeTarget(id), target)
            XCTAssertFalse(model.canUndo)
        }
        model.selection = nil
        XCTAssertFalse(model.applyReframe(plan, to: target))
        XCTAssertFalse(model.canUndo)
    }
}
