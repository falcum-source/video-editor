import AVFoundation
import CoreGraphics
import EditorCore
import XCTest
@testable import Editor

/// The preview's quality setting, the compositor's shortcuts for plain frames and the playback counters.
final class PreviewSpeedTests: XCTestCase {
    private let uhd = CGSize(width: 3840, height: 2160)

    func testPreviewRenderSizes() {
        XCTAssertEqual(PreviewQuality.full.renderSize(project: uhd, viewPixels: nil), uhd)
        XCTAssertEqual(PreviewQuality.half.renderSize(project: uhd, viewPixels: nil), CGSize(width: 1920, height: 1080))
        XCTAssertEqual(PreviewQuality.quarter.renderSize(project: uhd, viewPixels: nil), CGSize(width: 960, height: 540))
        // Not known yet: the project's size.
        XCTAssertEqual(PreviewQuality.auto.renderSize(project: uhd, viewPixels: nil), uhd)
        // An iPad preview 2000×1200 pixels: the picture fits its width.
        XCTAssertEqual(PreviewQuality.auto.renderSize(project: uhd, viewPixels: CGSize(width: 2000, height: 1200)),
                       CGSize(width: 2000, height: 1126))
        // Taller than wide: the height decides.
        XCTAssertEqual(PreviewQuality.auto.renderSize(project: uhd, viewPixels: CGSize(width: 4000, height: 540)),
                       CGSize(width: 960, height: 540))
        // Never above the project, and nearly its size is drawn whole.
        let hd = CGSize(width: 1920, height: 1080)
        XCTAssertEqual(PreviewQuality.auto.renderSize(project: hd, viewPixels: CGSize(width: 2732, height: 2048)), hd)
        XCTAssertEqual(PreviewQuality.auto.renderSize(project: hd, viewPixels: CGSize(width: 1800, height: 1013)), hd)
        // Even sides, at least 16.
        let odd = PreviewQuality.quarter.renderSize(project: CGSize(width: 1000, height: 30), viewPixels: nil)
        XCTAssertEqual(odd, CGSize(width: 250, height: 16))
        let tiny = PreviewQuality.half.renderSize(project: CGSize(width: 10, height: 10), viewPixels: nil)
        XCTAssertEqual(tiny, CGSize(width: 10, height: 10), "never larger than the project")
    }

    func testAdaptiveScaleOnlyShrinksAutomatic() {
        let view = CGSize(width: 2000, height: 1200)
        // Automatic, a level down: three quarters of the usual size.
        XCTAssertEqual(PreviewQuality.auto.renderSize(project: uhd, viewPixels: view, adaptive: 0.75),
                       CGSize(width: 1500, height: 844))
        // Never under a quarter of the project…
        XCTAssertEqual(PreviewQuality.auto.renderSize(project: uhd, viewPixels: view, adaptive: 0.1),
                       CGSize(width: 960, height: 540))
        // …or under the view when the view is smaller than that.
        let small = CGSize(width: 640, height: 360)
        XCTAssertEqual(PreviewQuality.auto.renderSize(project: uhd, viewPixels: small, adaptive: 0.375), small)
        // A size the user chose is kept.
        XCTAssertEqual(PreviewQuality.full.renderSize(project: uhd, viewPixels: view, adaptive: 0.5), uhd)
        XCTAssertEqual(PreviewQuality.half.renderSize(project: uhd, viewPixels: view, adaptive: 0.5),
                       CGSize(width: 1920, height: 1080))
    }

    func testViewSizeSlack() {
        let drawn = CGSize(width: 2000, height: 1126)
        XCTAssertTrue(PlayerEngine.near(CGSize(width: 2040, height: 1148), drawn))
        XCTAssertFalse(PlayerEngine.near(CGSize(width: 2400, height: 1350), drawn))
        XCTAssertFalse(PlayerEngine.near(CGSize(width: 1600, height: 900), drawn))
    }

    /// The playhead moving doesn't redraw every view that watches the player while it plays; `$time` and the
    /// clock still get each change.
    func testSeekingPausedAnnouncesThePlayhead() {
        let engine = PlayerEngine(previewQuality: .full)
        var announced = 0, sent: [Time] = []
        let a = engine.objectWillChange.sink { announced += 1 }
        let b = engine.$time.sink { sent.append($0) }
        // No timeline: the playhead stays at 0 and nothing is announced for it.
        engine.seek(to: Time(seconds: 2))
        XCTAssertEqual(engine.time, .zero)
        XCTAssertEqual(engine.clock.time, .zero)
        XCTAssertEqual(sent, [.zero])
        XCTAssertEqual(announced, 0)
        a.cancel(); b.cancel()
    }

    func testPreviewQualityIsSavedOnTheDevice() {
        let before = PreviewQuality.saved
        defer { PreviewQuality.saved = before }
        PreviewQuality.saved = .quarter
        XCTAssertEqual(PreviewQuality.saved, .quarter)
        XCTAssertEqual(PlayerEngine().previewQuality, .quarter)
        XCTAssertEqual(PlayerEngine(previewQuality: .full).previewQuality, .full)
    }

    func testDroppedFramesAndRate() {
        let stats = RenderStats(now: 0)
        let frame = FrameRate.fps30.frame
        func at(_ n: Int64) -> Time { Time(flicks: frame.flicks * n) }
        // Scrubbing (not playing) never counts.
        stats.asked(at(0), frame: frame)
        stats.asked(at(10), frame: frame)
        XCTAssertEqual(stats.take(now: 0).droppedFrames, 0)

        stats.setPlaying(true, now: 10)
        stats.asked(at(0), frame: frame)
        stats.drew(at(0), seconds: 0.004)
        stats.asked(at(1), frame: frame)
        stats.drew(at(1), seconds: 0.006)
        stats.asked(at(4), frame: frame)  // 2 and 3 skipped
        stats.drew(at(4), seconds: 0.005)
        stats.asked(at(100), frame: frame)  // a jump of over a second: not dropped
        let s = stats.take(now: 10.5)
        XCTAssertEqual(s.droppedFrames, 2)
        XCTAssertEqual(s.framesDrawn, 3)
        XCTAssertEqual(s.framesPerSecond, 6, accuracy: 1e-9)
        XCTAssertEqual(s.averageRenderMilliseconds, 5, accuracy: 1e-9)
        XCTAssertEqual(s.slowestRenderMilliseconds, 6, accuracy: 1e-9)
        // A new window: no frames since.
        let next = stats.take(now: 11)
        XCTAssertEqual(next.framesPerSecond, 0)
        XCTAssertEqual(next.slowestRenderMilliseconds, 0)
    }

    /// Every compositor draws with the same two contexts (a new compositor comes with every swapped drawing):
    /// one for the preview, one for export and the render cache.
    func testCompositorsShareTheirContexts() {
        let range = CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 1))
        let preview = FrameInstruction(timeRange: range, layers: [], frame: FrameRate.fps30.frame,
                                       filler: kCMPersistentTrackID_Invalid)
        let final = FrameInstruction(timeRange: range, layers: [], frame: FrameRate.fps30.frame,
                                     filler: kCMPersistentTrackID_Invalid, finalQuality: true)
        XCTAssertTrue(Compositor.context(for: preview) === Compositor.previewContext)
        XCTAssertTrue(Compositor.context(for: final) === Compositor.finalContext)
        XCTAssertFalse(Compositor.previewContext === Compositor.finalContext)
    }

    func testPlainLayer() {
        let clip = Clip(mediaID: UUID(), start: .zero, duration: Time(seconds: 4))
        func instruction(_ clips: [Clip], source: FrameLayer.Source = .track(1, orientation: .up)) -> FrameInstruction {
            FrameInstruction(timeRange: CMTimeRange(start: .zero, duration: Time(seconds: 4).cm),
                             layers: clips.map { FrameLayer(source: source, clip: $0, original: 1) },
                             frame: FrameRate.fps30.frame, filler: kCMPersistentTrackID_Invalid)
        }
        let mid = Time(seconds: 2)
        XCTAssertNotNil(Compositor.plainLayer(instruction([clip]), at: mid))
        var selected = clip
        selected.color.grade.secondary = HSLSecondary(hue: 125)
        XCTAssertNotNil(Compositor.plainLayer(instruction([selected]), at: mid))
        selected.color.grade.secondary?.showMask = true
        XCTAssertNil(Compositor.plainLayer(instruction([selected]), at: mid))
        selected.color.grade.off = [.secondary]
        XCTAssertNotNil(Compositor.plainLayer(instruction([selected]), at: mid))
        selected.color.exposure = 0.5
        XCTAssertNil(Compositor.plainLayer(instruction([selected]), at: mid))
        var fill = clip
        fill.transform.fit = .fill
        XCTAssertNotNil(Compositor.plainLayer(instruction([fill]), at: mid), "a fit mode alone only sizes it")

        XCTAssertNil(Compositor.plainLayer(instruction([clip, clip]), at: mid), "two layers")
        XCTAssertNil(Compositor.plainLayer(instruction([clip], source: .still(URL(fileURLWithPath: "/x.png"))), at: mid))
        var changed = clip
        changed.color.exposure = 1
        XCTAssertNil(Compositor.plainLayer(instruction([changed]), at: mid), "colour")
        changed = clip
        changed.effects = [Effect(kind: .vignette)]
        XCTAssertNil(Compositor.plainLayer(instruction([changed]), at: mid), "an effect")
        changed.effects[0].enabled = false
        XCTAssertNotNil(Compositor.plainLayer(instruction([changed]), at: mid), "a switched-off effect")
        changed = clip
        changed.blendMode = .screen
        XCTAssertNil(Compositor.plainLayer(instruction([changed]), at: mid), "blend mode")
        changed = clip
        changed.opacity = 0.5
        XCTAssertNil(Compositor.plainLayer(instruction([changed]), at: mid), "opacity")
        changed = clip
        changed.fadeIn = Time(seconds: 1)
        XCTAssertNil(Compositor.plainLayer(instruction([changed]), at: Time(seconds: 0.5)), "fading in")
        XCTAssertNotNil(Compositor.plainLayer(instruction([changed]), at: mid), "after the fade")
        changed = clip
        changed.transform.scale = 1.5
        XCTAssertNil(Compositor.plainLayer(instruction([changed]), at: mid), "zoomed")
        changed = clip
        changed.keyframes.x = [Keyframe(time: .zero, value: 0), Keyframe(time: Time(seconds: 4), value: 0.5)]
        XCTAssertNil(Compositor.plainLayer(instruction([changed]), at: mid), "moving by keyframes")
        XCTAssertNotNil(Compositor.plainLayer(instruction([changed]), at: .zero), "where the keyframes leave it in place")

        // Passed through only when nothing moves or scales.
        let picture = CGRect(x: 0, y: 0, width: 1280, height: 720)
        XCTAssertTrue(Compositor.isIdentity(Compositor.placement(picture, in: CGSize(width: 1280, height: 720), .identity)))
        XCTAssertFalse(Compositor.isIdentity(Compositor.placement(picture, in: CGSize(width: 640, height: 360), .identity)))
        XCTAssertFalse(Compositor.isIdentity(Compositor.placement(CGRect(x: 0, y: 0, width: 1280, height: 960),
                                                                   in: CGSize(width: 1280, height: 720), .identity)))
    }

    // MARK: With media

    private var root = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("preview-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testConcurrentStillTimelineOpensKeepOneReadableFiller() async throws {
        let cache = SampleMedia.FillerStore()
        let folder = root.appendingPathComponent("Filler")
        async let first = cache.open(in: folder)
        async let second = cache.open(in: folder)
        let pair = await (first, second)
        let a = try XCTUnwrap(pair.0)
        let b = try XCTUnwrap(pair.1)
        XCTAssertEqual(a.asset.url, b.asset.url)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 1)
        for source in [a, b] {
            let generator = AVAssetImageGenerator(asset: source.asset)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let image = try generator.copyCGImage(at: CMTime(value: 1, timescale: 1), actualTime: nil)
            XCTAssertEqual(image.width, 128)
        }
    }

    private func demo() async throws -> (Project, BuiltTimeline) {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let project = try await SampleMedia.makeDemoProject(in: store)
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        await library.open(project.media)
        let filler = await SampleMedia.filler()
        return (project, try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: filler)))
    }

    @MainActor
    func testMarkingKeepsThePendingSeekUnlessTheRecordingChanged() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let project = try await SampleMedia.makeDemoProject(in: store)
        let editor = EditorModel(project: project, store: store)
        defer { editor.release() }
        await editor.open()
        let sound = try XCTUnwrap(project.media.first { $0.kind == .audio })
        let reopened = await editor.library.prepare(sound)
        XCTAssertNotNil(reopened.audio)
        let player = editor.player
        let item = try XCTUnwrap(player.player.currentItem)
        let drawing = try XCTUnwrap(item.videoComposition)
        let cost = editor.performance.lastBuildMilliseconds
        let time = Time(seconds: 2)
        player.seek(to: time)
        let marker = try XCTUnwrap(editor.addMarker(name: "Keep"))
        editor.markIn()
        editor.markSourceIn(sound.id, at: time)
        editor.undo()
        editor.redo()
        XCTAssertTrue(player.player.currentItem === item)
        XCTAssertTrue(item.videoComposition === drawing)
        XCTAssertEqual(editor.performance.lastBuildMilliseconds, cost)
        XCTAssertEqual(player.clock.time, time)
        XCTAssertEqual(editor.project.markers.first, marker)
        XCTAssertEqual(editor.project.inPoint, time)
        XCTAssertNotNil(editor.project.sourceMarks(of: sound.id))

        // A version restore can replace just the recording at the same path.
        editor.library.install(reopened, for: sound.id)
        editor.markOut()
        let replaced = try XCTUnwrap(player.player.currentItem)
        XCTAssertFalse(replaced === item)
        editor.reloadPreview(immediately: true)
        let refreshed = try XCTUnwrap(player.player.currentItem)
        XCTAssertFalse(refreshed === replaced)
    }

    private func frame(_ asset: AVAsset, _ composition: AVVideoComposition, at seconds: Double) throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.videoComposition = composition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try generator.copyCGImage(at: CMTime(seconds: seconds, preferredTimescale: 600), actualTime: nil)
    }

    /// The average colour of a small patch; `x`, `y` are fractions of the picture from the top left.
    private func color(_ image: CGImage, x: Double, y: Double) throws -> [Int] {
        let side = 6
        let left = min(max(0, Int(x * Double(image.width)) - side / 2), image.width - side)
        let top = min(max(0, Int(y * Double(image.height)) - side / 2), image.height - side)
        let patch = try XCTUnwrap(image.cropping(to: CGRect(x: left, y: top, width: side, height: side)))
        var bytes = [UInt8](repeating: 0, count: 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        bytes.withUnsafeMutableBytes { raw in
            let context = CGContext(data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.interpolationQuality = .medium
            context?.draw(patch, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return [Int(bytes[0]), Int(bytes[1]), Int(bytes[2])]
    }

    /// A frame drawn at half size shows the same picture in the same places, at half the pixels: placement, titles
    /// and pictures work in the render size, not the project's.
    func testHalfSizeDrawsTheSamePicture() async throws {
        let (_, built) = try await demo()
        let half = try XCTUnwrap(built.videoComposition.mutableCopy() as? AVMutableVideoComposition)
        half.renderSize = PreviewQuality.half.renderSize(project: built.videoComposition.renderSize, viewPixels: nil)
        for seconds in [1.0, 3.5, 7.0] {
            let full = try frame(built.composition, built.videoComposition, at: seconds)
            let small = try frame(built.composition, half, at: seconds)
            XCTAssertEqual(small.width, Int(half.renderSize.width))
            XCTAssertEqual(small.height, Int(half.renderSize.height))
            for (x, y) in [(0.5, 0.5), (0.08, 0.9)] {
                let a = try color(full, x: x, y: y), b = try color(small, x: x, y: y)
                let close = zip(a, b).allSatisfy { abs($0 - $1) <= 40 }
                XCTAssertTrue(close, "at \(seconds) s, (\(x), \(y)): full \(a), half \(b)")
            }
        }
    }

    @MainActor
    func testAdaptiveDropAfterWindowGrowthCannotUpscaleDuringPlayback() async throws {
        let (_, built) = try await demo()
        let engine = PlayerEngine(previewQuality: .auto)
        let start = CGSize(width: 640, height: 360)
        engine.setViewPixelSize(start)
        engine.load(built)
        XCTAssertEqual(engine.drawingSize, start)
        engine.play()
        engine.setViewPixelSize(CGSize(width: 1280, height: 720))
        engine.adaptiveScale = 0.75
        XCTAssertTrue(engine.isPlaying)
        XCTAssertEqual(engine.drawingSize, start)
        XCTAssertTrue(engine.update(built))
        XCTAssertEqual(engine.drawingSize, start)
        engine.pause()
        XCTAssertEqual(engine.drawingSize, CGSize(width: 960, height: 540))
        engine.play()
        engine.adaptiveScale = 0.5
        XCTAssertEqual(engine.drawingSize, start)
        engine.pause()
    }

    /// Only the player's copy is drawn smaller; the built timeline (what export uses) keeps the project's size.
    @MainActor
    func testPreviewQualityOnlyChangesThePlayer() async throws {
        let (project, built) = try await demo()
        let projectSize = CGSize(width: project.settings.width, height: project.settings.height)
        let engine = PlayerEngine(previewQuality: .half)
        engine.load(built)
        let item = try XCTUnwrap(engine.player.currentItem)
        XCTAssertEqual(item.videoComposition?.renderSize,
                       PreviewQuality.half.renderSize(project: projectSize, viewPixels: nil))
        XCTAssertEqual(built.videoComposition.renderSize, projectSize, "export keeps the project's size")
        XCTAssertEqual(item.preferredForwardBufferDuration, 0.5)
        XCTAssertTrue(engine.player.automaticallyWaitsToMinimizeStalling)

        engine.previewQuality = .full
        XCTAssertTrue(engine.player.currentItem === item, "the same item plays on")
        XCTAssertEqual(item.videoComposition?.renderSize, projectSize)

        engine.setViewPixelSize(CGSize(width: projectSize.width / 4, height: projectSize.height))
        engine.previewQuality = .auto
        XCTAssertEqual(item.videoComposition?.renderSize,
                       PreviewQuality.scaled(projectSize, by: 0.25), "auto fits the view's pixels")
        // The frame rate is the project's, the same in the preview's copy.
        XCTAssertEqual(item.videoComposition?.frameDuration, project.settings.frameRate.frameCM)
        XCTAssertEqual(built.videoComposition.frameDuration, project.settings.frameRate.frameCM)
    }

    /// A plain clip the size of the project is shown as decoded (passed through), and still right.
    func testPlainClipIsPassedThrough() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        var project = try store.create(name: "Plain", settings: ProjectSettings(width: 640, height: 360, frameRate: .fps30))
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let file = root.appendingPathComponent("plain.mp4")
        let purple: SampleMedia.RGB = (150, 60, 200)
        try await SampleMedia.makeVideo(at: file, width: 640, height: 360, seconds: 2, color: purple, marker: false)
        let item = try await library.importFile(at: file, name: "Plain")
        let imported = try XCTUnwrap(library.entry(item.id))
        XCTAssertNotNil(imported.video)
        XCTAssertEqual(imported.asset.url.standardizedFileURL, library.url(item).standardizedFileURL)
        XCTAssertEqual(item.audioStreams, [])
        project.media.append(item)
        let track = try XCTUnwrap(project.videoTracks.first).id
        try project.insert(media: item.id, inTrack: track, at: .zero)
        let filler = await SampleMedia.filler()
        let built = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: filler))
        let instruction = try XCTUnwrap(built.videoComposition.instructions.first as? FrameInstruction)
        XCTAssertNotNil(Compositor.plainLayer(instruction, at: Time(seconds: 1)))

        let image = try frame(built.composition, built.videoComposition, at: 1)
        XCTAssertEqual(image.width, 640)
        let found = try color(image, x: 0.5, y: 0.5)
        XCTAssertTrue(zip(found, [150, 60, 200]).allSatisfy { abs($0 - $1) <= 45 }, "found \(found)")
    }
}

extension PreviewSpeedTests {
    func testMeterReadsCompositorOnlyAtMeasurementBoundaries() {
        let meter = PlaybackMeter()
        let counter = RenderStats(now: 0)
        var lookups = 0
        func source() -> RenderStats {
            lookups += 1
            return counter
        }
        let samples = (0...7200).compactMap { tick -> PlaybackStats? in
            let sample = meter.sample(at: Double(tick) / 120, from: source())
            if tick % 4 == 0 { counter.drew(.zero, seconds: 0.015) }
            return sample
        }
        XCTAssertEqual(lookups, 61)
        XCTAssertEqual(samples.count, 60)
        XCTAssertTrue(samples.allSatisfy { $0.framesPerSecond == 30 })
    }

    func testMeterStartsAFullWindowAfterAReplacementOrPause() {
        let meter = PlaybackMeter()
        let first = RenderStats(now: 0)
        let second = RenderStats(now: 0)
        XCTAssertNil(meter.sample(at: 0, from: nil))
        XCTAssertNil(meter.sample(at: 1, from: first))
        first.drew(.zero, seconds: 0.1)
        meter.invalidate()
        XCTAssertNil(meter.sample(at: 1.5, from: first))
        XCTAssertEqual(meter.sample(at: 2, from: first)?.framesPerSecond, 1)
        meter.invalidate()
        XCTAssertNil(meter.sample(at: 2.5, from: second))
        second.drew(.zero, seconds: 0.05)
        XCTAssertNil(meter.sample(at: 3, from: second))
        XCTAssertEqual(meter.sample(at: 3.5, from: second)?.framesPerSecond, 1)
        meter.stop()
        second.drew(.zero, seconds: 0.02)
        XCTAssertNil(meter.sample(at: 10, from: second))
        XCTAssertEqual(meter.sample(at: 11, from: second)?.framesPerSecond, 0)
    }
}

extension PreviewSpeedTests {
    func testPeriodicObserverTakesOverWhenTheDisplayLinkGoesQuiet() {
        XCTAssertTrue(PlayerEngine.needsPeriodicTick(lastDisplay: nil, now: 3))
        for hz in [30.0, 60, 120] {
            XCTAssertFalse(PlayerEngine.needsPeriodicTick(lastDisplay: 3, now: 3 + 1 / hz))
        }
        XCTAssertTrue(PlayerEngine.needsPeriodicTick(lastDisplay: 3, now: 3.08))
        XCTAssertTrue(PlayerEngine.needsPeriodicTick(lastDisplay: 3, now: 5.2))
        XCTAssertFalse(PlayerEngine.needsPeriodicTick(lastDisplay: 5.2, now: 5.21))
    }

    func testLastDrawableFrameUsesTheProjectGrid() {
        for rate in [FrameRate.fps24, .ntsc30, .fps60] {
            let frame = rate.frame
            let end = rate.time(ofFrame: 300)
            XCTAssertEqual(PlayerEngine.lastFrameStart(duration: .zero, frame: frame), .zero)
            XCTAssertEqual(PlayerEngine.lastFrameStart(duration: frame, frame: frame), .zero)
            XCTAssertEqual(PlayerEngine.lastFrameStart(duration: end, frame: frame), end - frame)
            XCTAssertEqual(PlayerEngine.lastFrameStart(duration: end + Time(flicks: 1), frame: frame), end)
        }
    }

    @MainActor
    func testReplayDiscardsQueuedScrubsAndIgnoresLateEnd() async throws {
        let (_, built) = try await demo()
        let engine = PlayerEngine(previewQuality: .quarter)
        engine.load(built)
        defer { engine.load(nil) }
        let item = try XCTUnwrap(engine.player.currentItem)
        // All these taps arrive before the first seek completion can run on main.
        for _ in 0..<5 {
            engine.scrub(to: Time(seconds: 6))
            engine.scrub(to: engine.duration)
            engine.play()
            XCTAssertEqual(engine.clock.time, .zero)
            engine.pause()
        }
        engine.scrub(to: engine.duration)
        engine.play()
        // The end notification can already be on the main queue when Play is tapped.
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: item)
        XCTAssertTrue(engine.isPlaying)
        XCTAssertEqual(engine.clock.time, .zero)
        engine.pause()
        engine.seek(to: Time(seconds: 2))
        for _ in 0..<600 {
            let now = engine.player.currentTime()
            if now.isNumeric, abs(now.seconds - 2) < 0.01 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(engine.player.currentTime().seconds, 2, accuracy: 0.01)
        XCTAssertEqual(engine.player.rate, 0)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertTrue(engine.player.currentItem === item)
    }

    @MainActor
    func testEndPinsPictureAndReplayAdvancesOnSameItem() async throws {
        let (_, built) = try await demo()
        let engine = PlayerEngine(previewQuality: .quarter)
        engine.load(built)
        defer { engine.load(nil) }
        let item = try XCTUnwrap(engine.player.currentItem)
        engine.seek(to: engine.duration - Time(seconds: 0.4))
        engine.play()
        let last = (engine.duration - engine.frame).seconds
        for _ in 0..<800 {
            if !engine.isPlaying, engine.time == engine.duration,
               abs(item.currentTime().seconds - last) < 0.01 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(engine.isPlaying)
        XCTAssertEqual(engine.clock.time, engine.duration)
        XCTAssertEqual(item.currentTime().seconds, last, accuracy: 0.01)
        engine.play()
        XCTAssertEqual(engine.time, .zero)
        for _ in 0..<600 {
            if engine.time >= engine.frame { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(engine.isPlaying)
        XCTAssertGreaterThanOrEqual(engine.time, engine.frame)
        XCTAssertLessThan(engine.time, Time(seconds: 3))
        XCTAssertTrue(engine.player.currentItem === item)
    }
}

extension PreviewSpeedTests {
    func testSeekStartsFreshMeasurementButRealFrameGapsStillCount() throws {
        let counter = RenderStats(now: 0)
        let meter = PlaybackMeter()
        let frame = FrameRate.fps60.frame
        func ask(_ n: Int64) {
            let t = Time(flicks: n * frame.flicks)
            counter.asked(t, frame: frame)
            counter.drew(t, seconds: 0.004)
        }
        XCTAssertNil(meter.sample(at: 0, from: counter))
        ask(0)
        ask(1)
        meter.stop() // A 500 ms seek, then a second jump before the first lands.
        ask(31)
        ask(58)
        XCTAssertNil(meter.sample(at: 0.25, from: counter))
        ask(59)
        ask(62)
        let sample = try XCTUnwrap(meter.sample(at: 1.25, from: counter))
        XCTAssertEqual(sample.droppedFrames, 2)
        XCTAssertEqual(sample.framesPerSecond, 2)
        XCTAssertEqual(sample.framesDrawn, 6)
    }

    @MainActor
    func testLosingAudioWhileWaitingToReplayLeavesTheReviewedFramePaused() async throws {
        let (_, built) = try await demo()
        let engine = PlayerEngine(previewQuality: .quarter)
        engine.load(built)
        defer { engine.load(nil) }
        let item = try XCTUnwrap(engine.player.currentItem)
        let session = AVAudioSession.sharedInstance()
        let center = NotificationCenter.default
        func route(_ reason: AVAudioSession.RouteChangeReason) {
            center.post(name: AVAudioSession.routeChangeNotification, object: session,
                        userInfo: [AVAudioSessionRouteChangeReasonKey: reason.rawValue])
        }
        // No main-queue seek completion can run until the first suspension below.
        engine.seek(to: engine.duration)
        engine.play()
        route(.newDeviceAvailable)
        route(.categoryChange)
        XCTAssertTrue(engine.isPlaying)
        route(.oldDeviceUnavailable)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertEqual(engine.clock.time, .zero)
        engine.seek(to: Time(seconds: 2))
        engine.play()
        XCTAssertTrue(engine.isPlaying)
        center.post(name: AVAudioSession.interruptionNotification, object: session,
                    userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        XCTAssertFalse(engine.isPlaying)
        center.post(name: AVAudioSession.interruptionNotification, object: session,
                    userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue])
        for _ in 0..<600 {
            if abs(item.currentTime().seconds - 2) < 0.01 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(item.currentTime().seconds, 2, accuracy: 0.01)
        XCTAssertTrue(engine.player.currentItem === item)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertEqual(engine.player.rate, 0)
    }
}

extension PreviewSpeedTests {
    private func pictureSegments(_ composition: AVComposition) -> [AVCompositionTrackSegment] {
        // AVMutableCompositionTrack imports segments as an implicitly
        // unwrapped array. Flatten the immutable video tracks explicitly.
        composition.tracks(withMediaType: .video).flatMap { track in
            track.segments.filter { !$0.isEmpty }
        }
    }

    func testHighSpeedStillAndTransitionUseOneVisiblePictureInBothPipelines() async throws {
        let source = root.appendingPathComponent("120fps.mov")
        try await SampleMedia.makeVideo(at: source, width: 320, height: 180, seconds: 1, fps: 120,
                                        color: SampleMedia.demoGreen)
        let library = MediaLibrary(folder: root.appendingPathComponent("Media"))
        let item = try await library.importFile(at: source)
        var project = Project(name: "120 fps")
        project.settings.width = 320
        project.settings.height = 180
        project.settings.frameRate = .fps30
        project.media = [item]
        let track = project.videoTracks[0].id
        let first = try project.insert(media: item.id, inTrack: track, at: .zero)
        var transition = project
        let incoming = try transition.insert(media: item.id, inTrack: track, at: first.end)
        try transition.setTransition(incoming.id, Transition())
        let freeze = try project.freezeFrame(at: Time(seconds: 0.5), duration: Time(seconds: 2), in: first.id)
        let sample = FrameRate(120).frame
        for preview in [true, false] {
            let resolver: MediaResolver? = preview ? .originals(library) : nil
            let built = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: nil, media: resolver))
            let segments = pictureSegments(built.composition)
            let held = try XCTUnwrap(segments.first { Time($0.timeMapping.target.start) == freeze.start })
            XCTAssertEqual(Time(held.timeMapping.source.start), freeze.sourceStart)
            XCTAssertEqual(Time(held.timeMapping.source.duration), sample)
            for at in [0.7, 2.3] {
                let still = try frame(built.composition, built.videoComposition, at: at)
                let white = try color(still, x: 0.5, y: 0.125)
                XCTAssertTrue(white.allSatisfy { $0 > 200 }, "The moving marker should stay centred")
                let green = try color(still, x: 0.5, y: 0.75)
                XCTAssertGreaterThan(green[1], 100)
            }
            let cut = try XCTUnwrap(CompositionBuilder.build(transition, library: library, filler: nil, media: resolver))
            let parts = pictureSegments(cut.composition)
            XCTAssertTrue(parts.contains { Time($0.timeMapping.target.start) == incoming.start
                && Time($0.timeMapping.source.start) == .zero && Time($0.timeMapping.source.duration) == incoming.duration })
            let handles = parts.filter { Time($0.timeMapping.source.duration) != Time($0.timeMapping.target.duration) }
            XCTAssertEqual(handles.count, 2)
            for handle in handles { XCTAssertEqual(Time(handle.timeMapping.source.duration), sample) }
        }
    }
}

extension PreviewSpeedTests {
    /// A stationary screen followed by an irregular high-rate burst. The
    /// last capture frame is white and every earlier picture is black.
    private func makeReplay(at url: URL, end: Int64) async throws -> [Time] {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        defer { if writer.status == .writing { writer.cancelWriting() } }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 90,
            AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: false]
        ])
        writer.movieTimeScale = 60_000
        input.mediaTimeScale = 60_000
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 90
        ])
        guard writer.canAdd(input) else { throw ProxyFailure.cantWrite }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? ProxyFailure.cantWrite }
        writer.startSession(atSourceTime: .zero)
        var times = Array(stride(from: Int64(0), to: 3_390_000, by: 15_000))
        times += [3_390_000, 3_395_919, 3_396_411, 3_397_033, 3_398_042, end - 1_000, end - 500]
        let deadline = Date().addingTimeInterval(20)
        for at in times {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing, Date() < deadline else { throw ProxyFailure.cantWrite }
                try await Task.sleep(for: .milliseconds(1))
            }
            var made: CVPixelBuffer?
            let pool = try XCTUnwrap(adaptor.pixelBufferPool)
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess, let buffer = made,
                  CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw ProxyFailure.cantWrite }
            guard let base = CVPixelBufferGetBaseAddress(buffer) else {
                CVPixelBufferUnlockBaseAddress(buffer, [])
                throw ProxyFailure.cantWrite
            }
            memset(base, at == times.last ? 255 : 0, CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: at, timescale: 60_000))
            else { throw writer.error ?? ProxyFailure.cantWrite }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: end, timescale: 60_000))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? ProxyFailure.cantWrite }
        return times.map { Time(CMTime(value: $0, timescale: 60_000)) }
    }

    @MainActor
    func testReplayProxyRetainsVariableTimestampsAndRejectsMissingTail() async throws {
        let original = root.appendingPathComponent("replay.mov")
        let times = try await makeReplay(at: original, end: 3_400_200)
        let library = MediaLibrary(folder: root.appendingPathComponent("Media"))
        let item = try await library.importFile(at: original)
        let loaded = try XCTUnwrap(library.entry(item.id))
        let track = try XCTUnwrap(loaded.video)
        let traitsFound = await ProxyMaker.traits(of: track)
        let traits = try XCTUnwrap(traitsFound)
        XCTAssertEqual(item.duration, Time(seconds: 56.67))
        let manager = MediaManager(library: library, projectFolder: root)
        let url = root.appendingPathComponent("proxy.mov")
        try await MediaReadWorker().proxy(loaded.asset, id: track.trackID, traits: traits,
                                          to: url, flag: JobFlag()) { _ in }
        let opened = await manager.openProxy(url, for: item.id)
        let copy = try XCTUnwrap(opened)
        let proxy = try XCTUnwrap(copy.video)
        XCTAssertEqual(MediaOptimizer.frameTimes(asset: copy.asset, track: proxy, limit: nil), times)
        XCTAssertEqual(copy.hold.track, loaded.hold.track)
        let short = root.appendingPathComponent("short.mov")
        _ = try await makeReplay(at: short, end: 3_400_000)
        let rejected = await manager.openProxy(short, for: item.id)
        XCTAssertNil(rejected)
    }

    @MainActor
    func testPlainDrawingCannotReuseAVMappingAcrossReverseAndRamp() async throws {
        let source = root.appendingPathComponent("retimed.mov")
        try await SampleMedia.makeVideo(at: source, width: 160, height: 90, seconds: 2, color: SampleMedia.demoGreen)
        let library = MediaLibrary(folder: root.appendingPathComponent("Media"))
        let item = try await library.importFile(at: source)
        var project = Project(name: "Remap")
        project.settings.frameRate = .fps30
        project.media = [item]
        let index = try XCTUnwrap(project.tracks.firstIndex { $0.kind == .video })
        let first = Clip(mediaID: item.id, start: .zero, duration: Time(seconds: 1))
        func build(_ clip: Clip) throws -> BuiltTimeline {
            project.tracks[index].clips = [clip]
            return try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: nil, media: .originals(library)))
        }
        let engine = PlayerEngine(previewQuality: .half)
        engine.load(try build(first))
        XCTAssertTrue(engine.update(try build(first)))
        var ramp = first
        ramp.speedRamp = [SpeedKey(time: .zero, speed: 0.5), SpeedKey(time: first.duration, speed: 1.5)]
        XCTAssertFalse(engine.update(try build(ramp)))
        var reverse = first
        reverse.reversed = true
        XCTAssertFalse(engine.update(try build(reverse)))
        XCTAssertTrue(engine.update(try build(first)))
    }

    func testOffGridAudioOutRetainsLastVideoSampleAtFiftySixSeconds() async throws {
        let source = root.appendingPathComponent("off-grid.mov")
        _ = try await makeReplay(at: source, end: 3_400_000)
        let library = MediaLibrary(folder: root.appendingPathComponent("Media"))
        var item = try await library.importFile(at: source)
        // Simulate an existing clip saved with a slightly longer audio out.
        item.duration = Time(seconds: 56.667)
        let entry = await library.prepare(item)
        library.install(entry, for: item.id)
        var project = Project(name: "Saved off-grid out")
        project.settings.width = 160
        project.settings.height = 90
        project.settings.frameRate = .fps30
        project.media = [item]
        let index = try XCTUnwrap(project.tracks.firstIndex { $0.kind == .video })
        project.tracks[index].clips = [Clip(mediaID: item.id, start: .zero, duration: item.duration)]
        for preview in [true, false] {
            let resolver: MediaResolver? = preview ? .originals(library) : nil
            let built = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: nil, media: resolver))
            XCTAssertEqual(built.duration, item.duration)
            let last = try frame(built.composition, built.videoComposition, at: 1700.0 / 30)
            XCTAssertTrue(try color(last, x: 0.5, y: 0.5).allSatisfy { $0 > 200 })
        }
    }
}
