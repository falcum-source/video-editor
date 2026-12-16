import EditorCore
import SwiftUI
import UIKit
import XCTest
@testable import Editor

final class InspectorSliderTests: XCTestCase {
    @MainActor
    func testDragDiscreteEditCancellationAndRemovalRespectUndoBoundaries() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var project = Project(name: "Inspector")
        let item = MediaItem(name: "Camera", kind: .video, fileName: "camera.mov", duration: Time(seconds: 3))
        project.media = [item]
        let clip = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        let model = EditorModel(project: project, store: ProjectStore(root: root))
        defer {
            model.close()
            model.versionKeeper.flush()
            try? FileManager.default.removeItem(at: root)
        }
        model.selection = clip.id
        XCTAssertTrue(model.editorSetColorKeyframing(.exposure, true))
        let before = model.project
        let value = Binding<Double>(get: { 0 }, set: { amount in
            XCTAssertTrue(model.isDragging, "The first write belongs to this drag")
            XCTAssertTrue(model.editorSetColorValue(.exposure, amount))
        })
        let view = InspectorSlider(model: model, label: "Exposure", reading: "0.00", value: value,
                                   limits: -3...3, step: 0.01, action: "Adjust Exposure")
        let coordinator = view.makeCoordinator()
        let slider = UISlider()
        slider.minimumValue = -3
        slider.maximumValue = 3
        coordinator.begin()
        for sample: Float in [0.12, 0.98, 1.22] {
            slider.value = sample
            coordinator.change(slider)
        }
        coordinator.finish()
        coordinator.finish()
        XCTAssertFalse(model.isDragging)
        XCTAssertEqual(model.undoName, "Adjust Exposure")
        XCTAssertNotEqual(model.project, before)
        model.undo()
        XCTAssertEqual(model.project, before)
        XCTAssertEqual(model.undoName, "Animate Exposure")

        coordinator.begin()
        coordinator.change(slider)
        coordinator.cancel()
        XCTAssertFalse(model.isDragging)
        XCTAssertEqual(model.project, before)

        coordinator.change(slider) // Keyboard or VoiceOver, no touch events.
        XCTAssertFalse(model.isDragging)
        XCTAssertNotEqual(model.project, before)
        model.undo()
        XCTAssertEqual(model.project, before)

        coordinator.begin()
        coordinator.change(slider)
        InspectorSlider.dismantleUIView(slider, coordinator: coordinator)
        XCTAssertFalse(model.isDragging)
        model.undo()
        XCTAssertEqual(model.project, before)

        model.beginDrag()
        coordinator.change(slider)
        coordinator.finish()
        XCTAssertTrue(model.isDragging, "A second control cannot end another control's drag")
        XCTAssertEqual(model.project, before)
        model.cancelDrag()
    }
}
