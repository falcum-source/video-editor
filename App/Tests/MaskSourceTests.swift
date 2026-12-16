import AVFoundation
import CoreImage
import EditorCore
import XCTest
@testable import Editor

final class MaskSourceTests: XCTestCase {
    func testReplacingTheOpenVideoCannotReuseItsPreviousSubjectMask() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MediaLibrary(folder: directory)
        var project = Project(name: "Subjects")
        let item = MediaItem(name: "Camera", kind: .video, fileName: "camera.mov", duration: Time(seconds: 1),
                             width: 320, height: 180, frameRate: .fps30)
        project.media = [item]
        let clip = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        _ = try project.addEffect(.removeBackground, to: clip.id)
        let source = library.url(item)
        try await SampleMedia.makeVideo(at: source, width: item.width, height: item.height,
                                        seconds: 1, color: SampleMedia.demoGreen)
        await library.open(project.media)
        func key() throws -> MaskCache.Key {
            let timeline = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: nil))
            let instruction = try XCTUnwrap(timeline.videoComposition.instructions.first as? FrameInstruction)
            let layer = try XCTUnwrap(instruction.layers.first)
            XCTAssertEqual(layer.clip.id, clip.id)
            return MaskCache.Key(picture: layer.maskSource, time: 0, anySubject: false, accurate: true,
                                 width: item.width, height: item.height)
        }
        let first = try key()
        XCTAssertNotEqual(first.picture, 0)
        let masks = MaskCache()
        masks.keep(CIImage(color: .white), for: first)
        XCTAssertNotNil(try masks.mask(key()))
        // Same path, dimensions, composition track and media identifiers. Only the file changes.
        let red = directory.appendingPathComponent("replacement.mov")
        try await SampleMedia.makeVideo(at: red, width: item.width, height: item.height,
                                        seconds: 1, color: SampleMedia.demoRed)
        try Data(contentsOf: red).write(to: source, options: .atomic)
        let replacement = await library.prepare(item)
        library.install(replacement, for: item.id)
        let second = try key()
        XCTAssertNotEqual(second.picture, 0)
        XCTAssertNotEqual(second, first)
        XCTAssertNil(masks.mask(second))
    }

    func testRelinkingAStillKeepsTheClipButChangesTheMaskKey() throws {
        let library = MediaLibrary(folder: FileManager.default.temporaryDirectory)
        var project = Project(name: "Photos")
        let item = MediaItem(name: "Portrait", kind: .image, fileName: "a.png", duration: .zero)
        project.media = [item]
        let clip = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        _ = try project.addEffect(.removeBackground, to: clip.id)
        func key() throws -> Int {
            let timeline = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: nil))
            let instruction = try XCTUnwrap(timeline.videoComposition.instructions.first as? FrameInstruction)
            return try XCTUnwrap(instruction.layers.first).maskSource
        }
        let first = try key()
        XCTAssertNotEqual(first, 0)
        project.media[0].fileName = "b.png"
        XCTAssertNotEqual(try key(), first)
        project.media[0].fileName = "a.png"
        XCTAssertEqual(try key(), first)
    }
}
