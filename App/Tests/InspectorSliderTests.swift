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

    @MainActor
    func testInterruptedReleaseNeverChangesTheNextDragOrEditor() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var project = Project(name: "Drag owner")
        let item = MediaItem(name: "Camera", kind: .video, fileName: "camera.mov", duration: Time(seconds: 3))
        project.media = [item]
        let clip = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        let model = EditorModel(project: project, store: ProjectStore(root: root), exportOnly: true)
        let other = EditorModel(project: project, store: ProjectStore(root: root), exportOnly: true)
        defer {
            model.release()
            other.release()
            try? FileManager.default.removeItem(at: root)
        }
        model.selection = clip.id
        other.selection = clip.id
        func control(_ editor: EditorModel) -> InspectorSlider {
            let binding = Binding<Double>(get: { 0 }, set: {
                XCTAssertTrue(editor.editorSetColorValue(.exposure, $0))
            })
            return InspectorSlider(model: editor, label: "Exposure", reading: "0", value: binding, limits: -3...3)
        }
        let slider = UISlider()
        let old = control(model).makeCoordinator()
        for switchEditor in [false, true] {
            for cancel in [false, true] {
                old.control = control(model)
                old.begin()
                slider.value = 0.25
                old.change(slider)
                XCTAssertNotEqual(model.project, project)
                let next = switchEditor ? other : model
                if switchEditor {
                    old.control = control(other)
                } else if cancel {
                    model.cancelDrag()
                } else {
                    model.undo()
                }
                let active = control(next).makeCoordinator()
                active.begin()
                slider.value = 0.5
                active.change(slider)
                let working = next.project
                XCTAssertNotEqual(working, project)
                slider.value = 0.75
                old.change(slider)
                old.change(slider)
                if cancel { old.cancel() }
                else { InspectorSlider.dismantleUIView(slider, coordinator: old) }
                XCTAssertTrue(next.isDragging)
                XCTAssertEqual(next.project, working)
                if switchEditor {
                    XCTAssertFalse(model.isDragging)
                    XCTAssertEqual(model.project, project)
                }
                active.finish()
                XCTAssertEqual(next.undoName, "Exposure")
                next.undo()
                XCTAssertEqual(next.project, project)
            }
        }
    }

    @MainActor
    func testTouchAutomationOnlyWritesOnReleaseAndDiscardsInterruptedDrags() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let project = Project(name: "Touch")
        let model = EditorModel(project: project, store: ProjectStore(root: root), exportOnly: true)
        defer {
            model.release()
            try? FileManager.default.removeItem(at: root)
        }
        var touch = MixerTouch()
        let value = Binding<Double>(get: { 1 }, set: { next in
            XCTAssertFalse(model.isDragging)
            touch.record(next, at: .zero)
        })
        let recording = InspectorSlider.Recording(begin: {
            touch.begin(rate: .fps30, strip: .master, parameter: .volume)
        }, finish: {
            guard let points = touch.finish(at: .zero, strip: .master, parameter: .volume) else { return }
            XCTAssertTrue(model.writeMixAutomation(points, parameter: .volume, strip: .master))
        }, cancel: { touch.cancel() })
        let view = InspectorSlider(model: model, label: "Master", reading: "0 dB", value: value,
                                   limits: 0...1, recording: recording)
        let coordinator = view.makeCoordinator()
        let slider = UISlider()
        coordinator.begin()
        slider.value = 0.5
        coordinator.change(slider)
        coordinator.cancel()
        coordinator.finish()
        XCTAssertNil(touch.pass)
        XCTAssertFalse(model.canUndo)

        coordinator.begin()
        coordinator.change(slider)
        slider.value = 0.25
        coordinator.change(slider)
        XCTAssertEqual(model.project, project)
        coordinator.finish()
        XCTAssertEqual(model.project.mixAutomation(.volume, of: .master).map(\.value), [0.25])
        model.undo()
        XCTAssertEqual(model.project, project)
        XCTAssertFalse(model.canUndo)

        coordinator.begin()
        coordinator.change(slider)
        InspectorSlider.dismantleUIView(slider, coordinator: coordinator)
        XCTAssertNil(touch.pass)
        XCTAssertEqual(model.project, project)
    }
}
