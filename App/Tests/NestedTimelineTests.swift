import EditorCore
import XCTest
@testable import Editor

final class NestedTimelineTests: XCTestCase {
    @MainActor
    func testMultiSelectionAndLayerScope() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let project = try await SampleMedia.makeDemoProject(in: store)
        let model = EditorModel(project: project, store: store)
        await model.open()
        defer { model.close() }
        let chosen = try XCTUnwrap(model.project.videoTracks.first).clips.prefix(2)
        model.select(chosen.map(\.id))
        XCTAssertTrue(model.perform(actionID: "sequence.nest"))
        let compound = try XCTUnwrap(model.selection)
        XCTAssertTrue(model.isCompoundClip(compound))
        XCTAssertTrue(model.perform(actionID: "sequence.open"))
        XCTAssertEqual(model.timelineNames.count, 2)
        XCTAssertEqual(model.project.videoTracks.first?.clips.map(\.mediaID), chosen.map(\.mediaID))
        XCTAssertTrue(model.perform(actionID: "sequence.adjustmentLayer"))
        let layer = try XCTUnwrap(model.selection)
        XCTAssertTrue(model.isAdjustmentLayer(layer))
        XCTAssertNil(model.rootProject.clip(layer))
        model.undo()
        XCTAssertFalse(model.isAdjustmentLayer(layer))
        XCTAssertTrue(model.perform(actionID: "sequence.close"))
        XCTAssertEqual(model.timelineNames, ["Main"])
        model.selection = compound
        XCTAssertTrue(model.perform(actionID: "sequence.unnest"))
        XCTAssertEqual(model.project.videoTracks.first?.clips.count, project.videoTracks.first?.clips.count)
        XCTAssertTrue(model.project.problems().isEmpty)
    }
}
