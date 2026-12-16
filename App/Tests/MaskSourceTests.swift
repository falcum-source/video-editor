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
        masks.keep(CIImage(color: .white), for: first, bytes: 1)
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

extension MaskSourceTests {
    func testByteBudgetReplacementAndQualityFallback() {
        let cache = MaskCache(byteLimit: 12)
        let mask = CIImage(color: .white)
        let a = MaskCache.Key(picture: 1, time: 0, anySubject: false, accurate: true, width: 10, height: 10)
        var b = a
        b.time = 1
        b.accurate = false
        cache.keep(mask, for: a, bytes: 9)
        cache.keep(mask, for: a, bytes: 4)
        cache.keep(mask, for: b, bytes: 8)
        var preview = a
        preview.accurate = false
        XCTAssertNotNil(cache.mask(preview))
        var final = b
        final.accurate = true
        XCTAssertNil(cache.mask(final))
        cache.keep(mask, for: final, bytes: 13)
        XCTAssertNil(cache.mask(final))
        XCTAssertNotNil(cache.mask(a))
        cache.keep(mask, for: final, bytes: 4)
        XCTAssertNil(cache.mask(a))
        XCTAssertNotNil(cache.mask(b))
        cache.removeAll()
        XCTAssertNil(cache.mask(b))
        cache.keep(mask, for: a, bytes: 12)
        XCTAssertNotNil(cache.mask(a))
    }

    func testOnlyUnchangedPhotoInputCanShareOneMaskAcrossTime() {
        let url = URL(fileURLWithPath: "/subject.heic")
        var clip = Clip(mediaID: UUID(), start: .zero, duration: Time(seconds: 10))
        clip.keyframes.scale = [Keyframe(time: .zero, value: 1), Keyframe(time: clip.end, value: 2)]
        clip.effects = [Effect(kind: .removeBackground)]
        var layer = FrameLayer(source: .still(url), clip: clip)
        XCTAssertTrue(layer.containsTweening)
        XCTAssertTrue(layer.unchangedPhoto)
        let animation = StillAnimation(frameDurations: [Time(seconds: 0.1), Time(seconds: 0.2)])
        for source: FrameLayer.Source in [.animated(url, animation), .track(1, orientation: .up), .nested([]), .adjustment] {
            XCTAssertFalse(FrameLayer(source: source, clip: clip).unchangedPhoto)
        }
        layer.clip.effects.insert(Effect(kind: .crop), at: 0)
        layer.clip.effects[0].parameters["left"]?.keyframes = clip.keyframes.scale
        XCTAssertFalse(layer.unchangedPhoto)
        layer.clip.effects[0] = Effect(kind: .filmGrain)
        XCTAssertFalse(layer.unchangedPhoto)
        layer.clip.effects[0].enabled = false
        XCTAssertTrue(layer.unchangedPhoto)
        layer.clip.stabilization = Stabilization(analysisID: UUID(), clipID: clip.id, sourceRange: clip.range)
        XCTAssertFalse(layer.unchangedPhoto)
    }

    @MainActor
    func testProxyReusesOnlyItsOwnVerifiedFramesAndKeepsOriginalAudio() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MediaLibrary(folder: directory.appendingPathComponent("media"))
        let original = directory.appendingPathComponent("camera.mov")
        let proxy = directory.appendingPathComponent("proxy.mov")
        try await SampleMedia.makeVideo(at: original, width: 320, height: 180, seconds: 1, color: SampleMedia.demoGreen)
        try FileManager.default.copyItem(at: original, to: proxy)
        let tone = directory.appendingPathComponent("tone.m4a")
        try SampleMedia.makeTone(at: tone, seconds: 1)
        let sound = await MediaLibrary.open(tone)
        let audio = try XCTUnwrap(sound?.audio)
        var item = try await library.importFile(at: original)
        var opened = try XCTUnwrap(library.entry(item.id))
        opened.audioTracks = [audio]
        library.install(opened, for: item.id)
        item.hasAudio = true
        item.audioStreams = await MediaLibrary.audioStreams(of: [audio])
        let manager = MediaManager(library: library, projectFolder: directory)
        var project = Project(name: "Proxy")
        project.media = [item]
        let clip = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        _ = try project.addEffect(.gaussianBlur, to: clip.id)
        _ = try project.addEffect(.removeBackground, to: clip.id)
        func key(_ source: MediaLibrary.Loaded) throws -> Int {
            let media = MediaResolver.originals(library).preferring { _ in source }
            let built = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: nil, media: media))
            let instruction = try XCTUnwrap(built.videoComposition.instructions.first as? FrameInstruction)
            let layer = try XCTUnwrap(instruction.layers.first)
            let inputs = try XCTUnwrap(layer.maskInputs)
            let key = inputs.key(at: 1, picture: layer.maskSource, pixelScale: 1, motionScale: nil)
            XCTAssertNotEqual(key, 0)
            XCTAssertNotEqual(key, inputs.key(at: 1, picture: layer.maskSource, pixelScale: 2, motionScale: nil))
            return key
        }
        let first = await manager.openProxy(proxy, for: item.id)
        let video = try XCTUnwrap(first)
        XCTAssertTrue(video.streams.first === audio)
        let identity = await MediaFileIdentity.read(proxy)
        XCTAssertEqual(video.fileIdentity, identity)
        let shared = try key(video)
        XCTAssertNotEqual(shared, 0)
        XCTAssertEqual(try key(video), shared)
        XCTAssertNotEqual(try key(opened), shared)
        try Data(contentsOf: original).write(to: proxy, options: .atomic)
        let refreshed = await manager.openProxy(proxy, for: item.id)
        let replacement = try XCTUnwrap(refreshed)
        XCTAssertNotEqual(replacement.fileIdentity, video.fileIdentity)
        XCTAssertNotEqual(try key(replacement), shared)
        withExtendedLifetime(sound) {}
    }
}
