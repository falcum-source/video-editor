import AVFoundation
import CoreGraphics
import EditorCore
import XCTest
@testable import Editor

/// Motion blur of movement inside the picture (optical flow between a frame and the media frame before it): a white
/// square sliding across a blue clip must come out smeared along its path, whether one frame is drawn alone (a
/// paused frame, a scrub) or the whole clip is exported.
final class MotionBlurTests: XCTestCase {
    private var root = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("motion-blur-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// 640×360 at 30 fps, one clip of half a second whose square (90 pixels, along the top edge) moves about 39
    /// pixels a frame. `blur`: with a motion blur effect at its defaults (180°, quality 2).
    private func makeProject(blur: Bool) async throws -> BuiltTimeline {
        let store = ProjectStore(root: root.appendingPathComponent("Projects-\(blur)", isDirectory: true))
        var project = try store.create(name: "Motion blur", settings: ProjectSettings(width: 640, height: 360, frameRate: .fps30))
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let file = root.appendingPathComponent("square-\(blur).mp4")
        try await SampleMedia.makeVideo(at: file, width: 640, height: 360, seconds: 0.5, fps: 30, color: SampleMedia.demoBlue)
        let item = try await library.importFile(at: file, name: "Square")
        project.media.append(item)
        let v1 = try XCTUnwrap(project.videoTracks.first).id
        let clip = try project.insert(media: item.id, inTrack: v1, at: .zero)
        if blur { try project.addEffect(.motionBlur, to: clip.id) }
        XCTAssertEqual(project.problems(), [])
        await library.open(project.media)
        let filler = await SampleMedia.filler()
        return try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: filler))
    }

    /// One frame drawn on its own, as the paused preview and a scrub draw it.
    private func frame(of asset: AVAsset, composition: AVVideoComposition?, at seconds: Double) throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.videoComposition = composition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try generator.copyCGImage(at: CMTime(seconds: seconds, preferredTimescale: 600), actualTime: nil)
    }

    /// How many pixels across the square's middle row are between the blue and the white: a sharp square has only
    /// a few at its edges (the video's own softness), a blurred one a long ramp on each side.
    private func smear(_ image: CGImage) throws -> Int {
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let drawn: Bool = bytes.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        XCTAssertTrue(drawn, "no bitmap to read the picture from")
        // The square fills the top quarter; its middle row, from the top (the bitmap's rows run down).
        let row = height / 8
        var count = 0
        for x in 0..<width {
            // Green: about 40 in the blue, 255 in the white.
            let g = Int(bytes[(row * width + x) * 4 + 1])
            if g > 80 && g < 210 { count += 1 }
        }
        return count
    }

    @MainActor
    func testSamePathReplacementReopensPlayerAndBothFlowLanes() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        var project = try store.create(name: "Change", settings: ProjectSettings(width: 640, height: 360, frameRate: .fps30))
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let file = root.appendingPathComponent("square.mp4")
        try await SampleMedia.makeVideo(at: file, width: 640, height: 360, seconds: 0.5, fps: 30, color: SampleMedia.demoBlue)
        let item = try await library.importFile(at: file, name: "Square")
        project.media.append(item)
        let clip = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        _ = try project.setSpeed(clip.id, 0.5)
        try project.setSlowMotionQuality(clip.id, .opticalFlow)
        try project.addEffect(.motionBlur, to: clip.id)

        func build() throws -> BuiltTimeline {
            let built = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: nil))
            let instruction = try XCTUnwrap(built.videoComposition.instructions.first as? FrameInstruction)
            let layer = try XCTUnwrap(instruction.layers.first { $0.clip.id == clip.id })
            let loaded = try XCTUnwrap(library.entry(item.id))
            XCTAssertEqual(layer.blend?.loadID, loaded.loadID)
            XCTAssertEqual(layer.previous?.loadID, loaded.loadID)
            return built
        }
        let player = PlayerEngine()
        defer { player.load(nil) }
        player.load(try build())
        let first = try XCTUnwrap(player.player.currentItem)
        XCTAssertTrue(player.update(try build()), "A rebuild of the original lanes must stay live")

        let replacement = root.appendingPathComponent("replacement.mp4")
        try await SampleMedia.makeVideo(at: replacement, width: 640, height: 360, seconds: 0.5, fps: 30, color: SampleMedia.demoRed)
        try Data(contentsOf: replacement).write(to: library.url(item), options: .atomic)
        let changed = await library.prepare(item)
        library.install(changed, for: item.id)
        let next = try build()
        XCTAssertFalse(player.update(next))
        player.load(next, allowingReuse: true)
        let second = try XCTUnwrap(player.player.currentItem)
        XCTAssertFalse(first === second)
    }

    func testPausedFrameIsBlurred() async throws {
        let plain = try await makeProject(blur: false)
        let blurred = try await makeProject(blur: true)
        // The middle of the 8th frame: the square is near the middle, moving about 39 pixels a frame.
        let at = 7.5 / 30
        let sharp = try smear(frame(of: plain.composition, composition: plain.videoComposition, at: at))
        let smeared = try smear(frame(of: blurred.composition, composition: blurred.videoComposition, at: at))
        // At 180° each edge is spread over about half a frame's movement (about 20 pixels).
        XCTAssertGreaterThan(smeared, sharp + 12, "a single frame drawn alone isn't blurred (sharp \(sharp), blurred \(smeared))")
    }

    func testFirstFrameHasNothingToBlur() async throws {
        let plain = try await makeProject(blur: false)
        let blurred = try await makeProject(blur: true)
        // The clip's first frame: there is no frame before it in the media, so it is drawn as it is.
        let at = 0.5 / 30
        let sharp = try smear(frame(of: plain.composition, composition: plain.videoComposition, at: at))
        let smeared = try smear(frame(of: blurred.composition, composition: blurred.videoComposition, at: at))
        XCTAssertLessThanOrEqual(abs(smeared - sharp), 4, "the first frame changed (sharp \(sharp), blurred \(smeared))")
    }

    func testExportIsBlurred() async throws {
        var counts: [Int] = []
        for blur in [false, true] {
            let built = try await makeProject(blur: blur)
            let url = root.appendingPathComponent("export-\(blur).mp4")
            try await Exporter().export(built, to: url)
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            counts.append(try smear(frame(of: asset, composition: nil, at: 7.5 / 30)))
        }
        XCTAssertGreaterThan(counts[1], counts[0] + 12, "the export isn't blurred (sharp \(counts[0]), blurred \(counts[1]))")
    }
}

/// Optical-flow slow motion keeps the small copies of the last source frames and the motion between them.
final class FlowCacheTests: XCTestCase {
    private func buffer() throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &made)
        return try XCTUnwrap(made)
    }

    func testKeepsTheLastFramesBySourceFrameAndSize() throws {
        let cache = FlowCache(smallLimit: 2, fieldLimit: 1)
        let key = FlowFrameKey(media: UUID(), loadID: UUID(), reversed: false, frame: 10, extentWidth: 1920, extentHeight: 1080,
                               orientation: 1, context: ObjectIdentifier(cache))
        let a = try buffer(), b = try buffer(), c = try buffer()
        cache.keep(small: a, key, width: 480, height: 270)
        cache.keep(small: b, key.next, width: 480, height: 270)
        XCTAssertTrue(cache.small(key, width: 480, height: 270) === a)
        // Another size, the reversed copy or another frame is another picture.
        XCTAssertNil(cache.small(key, width: 240, height: 136))
        var reversed = key
        reversed.reversed = true
        XCTAssertNil(cache.small(reversed, width: 480, height: 270))
        // The least recently used goes first (frame 10 was just read).
        cache.keep(small: c, key.next.next, width: 480, height: 270)
        XCTAssertNil(cache.small(key.next, width: 480, height: 270))
        XCTAssertTrue(cache.small(key, width: 480, height: 270) === a)
        cache.keep(field: a, key, key.next, width: 480, height: 270)
        XCTAssertTrue(cache.field(key, key.next, width: 480, height: 270) === a)
        XCTAssertNil(cache.field(key.next, key.next.next, width: 480, height: 270))
        var replacement = key
        replacement.loadID = UUID()
        XCTAssertNil(cache.small(replacement, width: 480, height: 270))
        XCTAssertNil(cache.field(replacement, replacement.next, width: 480, height: 270))
        cache.removeAll()
        XCTAssertEqual(cache.count.smalls, 0)
        XCTAssertEqual(cache.count.fields, 0)
    }

    func testIsSafeFromSeveralThreads() throws {
        let cache = FlowCache()
        let key = FlowFrameKey(media: UUID(), loadID: UUID(), reversed: false, frame: 0, extentWidth: 64, extentHeight: 64,
                               orientation: 1, context: ObjectIdentifier(cache))
        let buffers = try (0..<8).map { _ in try buffer() }
        DispatchQueue.concurrentPerform(iterations: 200) { i in
            var k = key
            k.frame = Int64(i % 8)
            cache.keep(small: buffers[i % 8], k, width: 16, height: 16)
            _ = cache.small(k, width: 16, height: 16)
        }
        XCTAssertLessThanOrEqual(cache.count.smalls, 6)
    }
}

extension MotionBlurTests {
    func testBlockMotionFollowsBothEdgesAndLeavesBackgroundStill() {
        func square(_ left: Int) -> [Int] {
            var frame = [Int](repeating: 80, count: 160 * 90)
            for y in 0..<22 {
                for x in left..<(left + 22) { frame[y * 160 + x] = 255 }
            }
            return frame
        }
        let previous = square(59), now = square(69)
        for x in [68, 92] {
            let v = BlockMotion.displacement(now, previous, width: 160, height: 90, x: x, y: 12)
            XCTAssertEqual(v.x, -10, accuracy: 1)
            XCTAssertEqual(v.y, 0)
        }
        let background = BlockMotion.displacement(now, previous, width: 160, height: 90, x: 20, y: 12)
        XCTAssertEqual(background.x, 0)
        XCTAssertEqual(background.y, 0)
    }
}
