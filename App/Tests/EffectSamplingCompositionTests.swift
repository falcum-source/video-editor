import AVFoundation
import EditorCore
import XCTest
@testable import Editor

final class EffectSamplingCompositionTests: XCTestCase {
    func testRebuildingTheSameClipOnlyRequestsFramesUsedForBlur() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = MediaLibrary(folder: folder.appendingPathComponent("Media"))
        let url = folder.appendingPathComponent("game.mp4")
        try await SampleMedia.makeVideo(at: url, width: 640, height: 360, seconds: 1, fps: 30, color: SampleMedia.demoBlue)
        let item = try await library.importFile(at: url)
        var project = Project(name: "Blur", settings: ProjectSettings(width: 640, height: 360, frameRate: .fps60))
        project.media = [item]
        _ = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        let itemIndex = try XCTUnwrap(project.tracks.firstIndex { $0.kind == .video })
        var blur = Effect(kind: .motionBlur)
        func drawing() throws -> FrameInstruction {
            project.tracks[itemIndex].clips[0].effects = [blur]
            let built = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: nil,
                                                                media: .originals(library)))
            return try XCTUnwrap(built.videoComposition.instructions.first as? FrameInstruction)
        }
        let active = try drawing()
        XCTAssertNotNil(active.layers.first?.previous)
        XCTAssertEqual(active.requiredSourceTrackIDs?.count, 2)
        blur.enabled = false
        let off = try drawing()
        XCTAssertNotNil(off.plain)
        XCTAssertEqual(off.requiredSourceTrackIDs?.count, 1)
        blur.enabled = true
        blur.parameters["shutterAngle"]?.value = 0
        let closed = try drawing()
        XCTAssertNil(closed.layers.first?.previous)
        XCTAssertEqual(closed.requiredSourceTrackIDs?.count, 1)
        let end = Time(seconds: 0.5)
        blur.parameters["shutterAngle"]?.keyframes = [
            Keyframe(time: .zero, value: 0), Keyframe(time: end, value: 180)
        ]
        let keyed = try drawing()
        XCTAssertNil(keyed.plain)
        XCTAssertNotNil(keyed.layers.first?.previous)
        XCTAssertNil(EffectRenderer.flowQuality([blur], at: .zero))
        XCTAssertEqual(EffectRenderer.flowQuality([blur], at: end), 2)
        blur.parameters["quality"]?.keyframes = [Keyframe(time: .zero, value: 1)]
        let transformOnly = try drawing()
        XCTAssertNil(transformOnly.layers.first?.previous)
        XCTAssertEqual(transformOnly.requiredSourceTrackIDs?.count, 1)
        XCTAssertEqual(EffectRenderer.shutterAngle([blur], at: end), 180)
    }
}
