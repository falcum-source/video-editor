import AVFoundation
import EditorCore
import XCTest
@testable import Editor

final class RecordingCadenceCompositionTests: XCTestCase {
    func testOnlyPlainPreviewUsesSelectedDecoderCadence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var project = Project(name: "Recording", settings: ProjectSettings(width: 640, height: 360, frameRate: .fps60))
        let library = MediaLibrary(folder: root.appendingPathComponent("Media", isDirectory: true))
        let source = root.appendingPathComponent("recording.mp4")
        try await SampleMedia.makeVideo(at: source, width: 640, height: 360, seconds: 1, fps: 30, color: SampleMedia.demoRed)
        let item = try await library.importFile(at: source)
        project.media = [item]
        let track = project.videoTracks[0].id
        _ = try project.insert(media: item.id, inTrack: track, at: .zero)
        var regular = try XCTUnwrap(library.entry(item.id))
        // Specify timing explicitly. Some simulator codecs report no minimum.
        regular.hold.minimum = FrameRate.fps30.frame
        regular.hold.nominal = FrameRate.fps30.frame
        let resolver = MediaResolver { _ in regular }

        func drawing(_ p: Project, _ media: MediaResolver?) throws -> FrameInstruction {
            let built = try XCTUnwrap(CompositionBuilder.build(p, library: library, filler: nil, media: media))
            XCTAssertEqual(Time(built.videoComposition.frameDuration), FrameRate.fps60.frame)
            XCTAssertEqual(built.duration, p.duration)
            return try XCTUnwrap(built.videoComposition.instructions.first as? FrameInstruction)
        }
        XCTAssertEqual(try drawing(project, resolver).sourceFrame, FrameRate.fps30.frame)
        XCTAssertNil(try drawing(project, nil).sourceFrame)
        var variable = regular
        variable.hold.minimum = FrameRate.fps60.frame
        XCTAssertNil(try drawing(project, resolver.preferring { _ in variable }).sourceFrame)
        variable.hold.nominal = nil
        XCTAssertNil(try drawing(project, resolver.preferring { _ in variable }).sourceFrame)

        let index = try XCTUnwrap(project.tracks.firstIndex { $0.id == track })
        var changed = project
        changed.tracks[index].clips[0].freeze = true
        XCTAssertNil(try drawing(changed, resolver).sourceFrame)
        changed = project
        changed.tracks[index].clips[0].fadeIn = Time(seconds: 0.5)
        XCTAssertNil(try drawing(changed, resolver).sourceFrame)

        let settings = RenderCacheSettings(width: 640, height: 360, salt: "test")
        let unit = try XCTUnwrap(RenderCachePlan.units(project, settings: settings).first)
        let cache = RenderCacheStore(projectID: project.id, root: root.appendingPathComponent("Render"))
        try FileManager.default.createDirectory(at: cache.folder, withIntermediateDirectories: true)
        try await SampleMedia.makeVideo(at: cache.url(for: unit.hash), width: 640, height: 360,
                                        seconds: 1, fps: 60, color: SampleMedia.demoGreen)
        let opened = await cache.open(unit.hash)
        let file = try XCTUnwrap(opened)
        let units = RenderedUnits(settings: settings, files: [unit.hash: file],
                                  plan: { RenderCachePlan.units($0, settings: settings, hashing: $1) })
        let cached = try drawing(project, resolver.rendering(units))
        XCTAssertEqual(cached.layers.first?.clip.mediaID, RenderSubstitution.mediaID)
        XCTAssertNil(cached.sourceFrame)
    }
}
