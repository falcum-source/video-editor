import EditorCore
import XCTest
@testable import Editor

/// The keyframe graph's edits on a real model (EditorModel+KeyframeGraph.swift): each is one undo step.
final class KeyframeGraphEngineTests: XCTestCase {
    private var root = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("graph-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testGraphEditsAreUndoSteps() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let project = try await SampleMedia.makeDemoProject(in: store)
        let model = await MainActor.run { EditorModel(project: project, store: store) }
        await model.open()
        await MainActor.run {
            defer { model.close() }
            let clip = model.project.videoTracks[0].clips[0]
            let a = clip.start + Time(seconds: 0.5), b = clip.start + Time(seconds: 1.5)
            // Two opacity keyframes through the generic edit path (the screens set them with their own buttons).
            XCTAssertTrue(model.edit("Keyframe") { try $0.setKeyframe(.opacity, of: clip.id, at: a, value: 0) })
            XCTAssertTrue(model.edit("Keyframe") { try $0.setKeyframe(.opacity, of: clip.id, at: b, value: 1) })
            let times = model.allKeyframeTimes(.clip(.opacity), of: clip.id)
            XCTAssertEqual(times.count, 2)

            XCTAssertTrue(model.setKeyframeInterpolation(.easyEase, .clip(.opacity), of: clip.id, at: times))
            XCTAssertEqual(model.undoName, "Keyframe interpolation")
            let graph = model.keyframeGraph(.clip(.opacity), of: clip.id, range: clip.range, count: 20)
            XCTAssertEqual(graph?.keyframes.map(\.interpolation), [.easyEase, .easyEase])

            XCTAssertNotNil(model.moveKeyframes(.clip(.opacity), of: clip.id, at: [b], by: Time(seconds: 0.5)))
            XCTAssertEqual(model.undoName, "Move keyframes")
            // Passing the other keyframe is refused and changes nothing.
            XCTAssertNil(model.moveKeyframes(.clip(.opacity), of: clip.id, at: [a], by: Time(seconds: 3)))
            XCTAssertEqual(model.undoName, "Move keyframes")

            XCTAssertTrue(model.copyKeyframes(.clip(.opacity), of: clip.id, at: [a]))
            XCTAssertTrue(model.canPasteKeyframes)

            XCTAssertTrue(model.setMotionPath(true, of: clip.id))
            XCTAssertEqual(model.undoName, "Motion path")
            model.undo()
            XCTAssertNil(model.project.clip(clip.id)?.keyframes.motionPath)
            model.undo()
            XCTAssertEqual(model.allKeyframeTimes(.clip(.opacity), of: clip.id), times)
            XCTAssertEqual(model.project.problems(), [])
        }
    }
}
