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

    @MainActor
    func testColorGraphUsesParameterLimitsAndUndoesOnlyTheEditedChannel() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = Project(name: "Grade")
        project.settings.frameRate = .fps30
        let media = MediaItem(name: "Interview", kind: .video, fileName: "clip.mov", duration: Time(seconds: 4),
                              width: 1280, height: 720, frameRate: .fps30, hasAudio: false)
        project.media = [media]
        let clip = try project.insert(media: media.id, inTrack: project.videoTracks[0].id, at: .zero)
        let first = Time(seconds: 1), second = Time(seconds: 2)
        try project.setColorKeyframing(.exposure, true, of: clip.id, at: first)
        try project.setColorValue(.exposure, 2, of: clip.id, at: second)
        try project.setColorKeyframing(.vignetteAmount, true, of: clip.id, at: second)
        let model = EditorModel(project: project, store: store, exportOnly: true)
        defer { model.release() }
        for parameter in ColorParameter.allCases {
            XCTAssertEqual(model.keyframeValueLimits(.color(parameter), of: clip.id), parameter.range)
        }
        let channel = KeyframeTrack.color(.exposure).graphProperty
        let times = model.allKeyframeTimes(channel, of: clip.id)
        XCTAssertEqual(times, [first, second])
        XCTAssertTrue(model.setKeyframeInterpolation(.easyEase, channel, of: clip.id, at: times))
        let before = try XCTUnwrap(model.keyframeGraph(channel, of: clip.id, range: clip.range))
        XCTAssertEqual(before.keyframes.map(\.interpolation), [.easyEase, .easyEase])
        XCTAssertTrue(before.samples.contains { $0.speed > 0 })
        let step = project.settings.frameRate.frame
        XCTAssertEqual(model.moveKeyframes(channel, of: clip.id, at: [second], by: step, valueBy: 4), [second + step])
        let edited = try XCTUnwrap(model.project.clip(clip.id))
        XCTAssertEqual(edited.color.keyframes[.exposure]?.last?.value, 3)
        XCTAssertEqual(edited.color.keyframes[.vignetteAmount], project.clip(clip.id)?.color.keyframes[.vignetteAmount])
        XCTAssertEqual(model.undoName, "Move keyframes")
        model.undo()
        XCTAssertEqual(model.keyframeGraph(channel, of: clip.id, range: clip.range), before)
        XCTAssertEqual(model.project.problems(), [])
    }

    @MainActor
    func testOneDragIsOneUndoAndCancelRestoresRemappedKey() throws {
        var project = Project(name: "Retimed graph")
        let item = MediaItem(name: "Interview", kind: .video, fileName: "interview.mov", duration: Time(seconds: 10))
        project.media = [item]
        let id = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero).id
        try project.setKeyframe(.opacity, of: id, at: Time(seconds: 3), value: 0.4)
        try project.setReversed(id, true)
        try project.setSpeedRamp(id, [SpeedKey(time: .zero, speed: 1), SpeedKey(time: Time(seconds: 4), speed: 2)])
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let model = EditorModel(project: project, store: store, exportOnly: true)
        defer { model.release() }
        let channel = KeyframedProperty.clip(.opacity)
        let first = try XCTUnwrap(model.allKeyframeTimes(channel, of: id).first)
        let frame = project.settings.frameRate.frame
        var time = first
        model.beginDrag()
        for _ in 0..<4 {
            time = try XCTUnwrap(model.moveKeyframes(channel, of: id, at: [time], by: frame, valueBy: 0.2)?.first)
        }
        model.endDrag("Move keyframes")
        let changed = model.project
        XCTAssertEqual(changed.clip(id)?.keyframes.opacity.first?.value, 1)
        XCTAssertEqual(model.undoName, "Move keyframes")
        model.undo()
        XCTAssertEqual(model.project, project)
        XCTAssertFalse(model.canUndo)
        model.redo()
        XCTAssertEqual(model.project, changed)
        model.beginDrag()
        XCTAssertNotNil(model.moveKeyframes(channel, of: id, at: [time], by: -frame, valueBy: -0.4))
        model.cancelDrag()
        XCTAssertEqual(model.project, changed)
        model.undo()
        XCTAssertEqual(model.project, project)
    }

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

    @MainActor
    func testGraphCannotStartStaleEditsButAcceptsLinkedSound() throws {
        var project = Project(name: "Graph focus")
        let media = MediaItem(name: "Take", kind: .video, fileName: "take.mov", duration: Time(seconds: 2),
                              width: 640, height: 360, frameRate: .fps30, hasAudio: true)
        project.media = [media]
        let track = project.videoTracks[0].id
        let first = try project.insert(media: media.id, inTrack: track, at: .zero)
        let sound = try XCTUnwrap(project.linkedSound(of: first))
        let second = try project.insert(media: media.id, inTrack: track, at: first.end)
        let model = EditorModel(project: project, store: ProjectStore(root: root), exportOnly: true)
        defer { model.release() }
        model.selection = second.id
        XCTAssertNil(KeyframeDragSession(model, clip: first.id, property: .clip(.opacity)))
        XCTAssertNil(KeyframeDragSession(model, clip: sound.id, property: .clip(.volume)))
        XCTAssertFalse(model.isDragging)
        model.selection = first.id
        let session = try XCTUnwrap(KeyframeDragSession(model, clip: sound.id, property: .clip(.volume)))
        model.selection = second.id
        XCTAssertFalse(session.finish(model, clip: sound.id, property: .clip(.volume), action: "Move keyframes"))
        XCTAssertFalse(model.isDragging)
        XCTAssertEqual(model.selection, second.id)
        XCTAssertFalse(model.canUndo)
    }
}
