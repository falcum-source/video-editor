import EditorCore
import XCTest
@testable import Editor

final class SharedEffectModelTests: XCTestCase {
    @MainActor
    func testDelayedPreviewPresetAndRemovalNeverRetargetAnUpdatedSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var p = Project(name: "Shared effects")
        let row = p.videoTracks[0].id
        let a = try p.insertTitle(TitleContent(text: "A"), inTrack: row, at: .zero)
        let b = try p.insertTitle(TitleContent(text: "B"), inTrack: row, at: a.end)
        let c = try p.insertTitle(TitleContent(text: "C"), inTrack: row, at: b.end)
        let model = EditorModel(project: p, store: ProjectStore(root: root), exportOnly: true)
        await model.open()
        defer { model.close() }
        model.select([a.id, b.id])
        let initial = model.project
        let group = try XCTUnwrap(model.selectedPictures)
        let target = EffectTarget(model: model, clip: group.clips[0], group: group)
        let preset = try XCTUnwrap(EffectPreset.builtIn.first)
        model.select([a.id, c.id])
        XCTAssertFalse(target.apply(.crop, to: model))
        XCTAssertFalse(target.apply(preset, to: model))
        XCTAssertEqual(model.project, initial)
        model.select([a.id, b.id])
        XCTAssertTrue(target.apply(preset, to: model))
        XCTAssertFalse(model.project.clip(a.id)?.effects.isEmpty ?? true)
        XCTAssertFalse(model.project.clip(b.id)?.effects.isEmpty ?? true)
        XCTAssertEqual(model.project.clip(c.id), initial.clip(c.id))
        model.undo()
        XCTAssertEqual(model.project, initial)
        model.select([a.id, b.id])
        XCTAssertTrue(target.apply(.gaussianBlur, to: model))
        let withBlur = model.project
        let shared = try XCTUnwrap(model.selectedPictures?.shared.first)
        model.beginDrag()
        for value in 11...31 {
            XCTAssertTrue(model.editShared(shared, .value("radius", Double(value), .zero), action: "Adjust effects"))
        }
        model.endDrag("Adjust effects")
        XCTAssertEqual(model.undoName, "Adjust effects")
        model.undo()
        XCTAssertEqual(model.project, withBlur)
        model.select([a.id, c.id])
        XCTAssertFalse(model.editShared(shared, .remove, action: "Remove effects"))
        XCTAssertEqual(model.project, withBlur)
    }
}
