import AVFoundation
import CoreGraphics
import EditorCore
import XCTest
@testable import Editor

/// The engine end to end on made-up media: building the timeline, the drawn frames, export and the player.
final class EngineTests: XCTestCase {
    private var root = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("engine-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Helpers

    private func makeStore() -> ProjectStore {
        ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
    }

    private func build(_ project: Project, in store: ProjectStore) async throws -> BuiltTimeline {
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        await library.open(project.media)
        let filler = await SampleMedia.filler()
        XCTAssertNotNil(filler, "the black filler video could not be made")
        return try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: filler))
    }

    /// The frame the preview and the export would show at a time.
    private func frame(of built: BuiltTimeline, at seconds: Double) throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: built.composition)
        generator.videoComposition = built.videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try generator.copyCGImage(at: CMTime(seconds: seconds, preferredTimescale: 600), actualTime: nil)
    }

    /// The colour around a point of a picture; `x` and `y` are fractions of its width and height from the top left.
    /// A few pixels are averaged, so video noise doesn't matter.
    private func color(of image: CGImage, x: Double, y: Double) throws -> (r: Int, g: Int, b: Int) {
        let side = 8
        let left = min(max(0, Int(x * Double(image.width)) - side / 2), max(0, image.width - side))
        let top = min(max(0, Int(y * Double(image.height)) - side / 2), max(0, image.height - side))
        let patch = try XCTUnwrap(image.cropping(to: CGRect(x: left, y: top, width: side, height: side)))
        var bytes = [UInt8](repeating: 0, count: 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let drawn: Bool = bytes.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(patch, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        XCTAssertTrue(drawn, "no bitmap to read the colour from")
        return (Int(bytes[0]), Int(bytes[1]), Int(bytes[2]))
    }

    private func assertColor(_ image: CGImage, x: Double, y: Double, near expected: SampleMedia.RGB, _ what: String,
                             file: StaticString = #filePath, line: UInt = #line) throws {
        let found = try color(of: image, x: x, y: y)
        // H.264 and the colour conversions on the way move every channel a little.
        let tolerance = 45
        let close = abs(found.r - Int(expected.r)) <= tolerance && abs(found.g - Int(expected.g)) <= tolerance
            && abs(found.b - Int(expected.b)) <= tolerance
        XCTAssertTrue(close, "\(what): found \(found), expected \(expected)", file: file, line: line)
    }

    /// A project of 640×360 at 30 fps (small, so frames are quick to draw) and the library of its media.
    private func makeSmallProject(_ name: String, in store: ProjectStore) throws -> (Project, MediaLibrary) {
        let settings = ProjectSettings(width: 640, height: 360, frameRate: .fps30)
        let project = try store.create(name: name, settings: settings)
        return (project, MediaLibrary(folder: store.mediaFolder(project.id)))
    }

    private func firstVideoTrack(_ project: Project) throws -> UUID {
        try XCTUnwrap(project.videoTracks.first).id
    }

    // MARK: Tests

    @MainActor
    func testStartingFromHomeRespectsCancellationAndAnAlreadyOpenEditor() async throws {
        let store = makeStore()
        let key = UUID().uuidString
        let session = AppSession(store: store, defaults: try XCTUnwrap(UserDefaults(suiteName: key)))
        defer { UserDefaults.standard.removePersistentDomain(forName: key) }
        try await ProjectStartMedia.files([]).start(in: session)
        try await ProjectStartMedia.photos([]).start(in: session)
        XCTAssertNil(session.current)
        XCTAssertTrue(store.summaries.isEmpty)

        let current = try session.newProject(name: "Keep editing")
        defer { current.release() }
        try await ProjectStartMedia.files([root.appendingPathComponent("late.mp4")]).start(in: session)
        XCTAssertTrue(session.current === current)
        XCTAssertNil(current.message)
        XCTAssertEqual(store.summaries.map(\.name), ["Keep editing"])
    }

    @MainActor
    func testStartWithPortraitVideoCutUndoReopenAndExport() async throws {
        let store = makeStore()
        let key = UUID().uuidString
        let session = AppSession(store: store, defaults: try XCTUnwrap(UserDefaults(suiteName: key)))
        defer { UserDefaults.standard.removePersistentDomain(forName: key) }
        try store.create(name: "Untitled")
        try store.create(name: "untitled 2")
        let portrait = root.appendingPathComponent("Z.mp4")
        let wide = root.appendingPathComponent("A.mp4")
        try await SampleMedia.makeVideo(at: portrait, width: 360, height: 640, seconds: 1, fps: 25,
                                        color: SampleMedia.demoBlue, marker: false)
        try await SampleMedia.makeVideo(at: wide, width: 640, height: 360, seconds: 1,
                                        color: SampleMedia.demoGreen, marker: false)
        try await ProjectStartMedia.files([portrait, wide]).start(in: session)
        let model = try XCTUnwrap(session.current)
        defer { model.release() }
        XCTAssertNil(model.message)
        XCTAssertTrue(model.isOpen)
        XCTAssertFalse(model.isImporting)
        XCTAssertEqual(model.project.name, "Untitled 3")
        XCTAssertEqual(model.project.settings.width, 360)
        XCTAssertEqual(model.project.settings.height, 640)
        XCTAssertEqual(model.project.settings.frameRate, .fps25)
        XCTAssertEqual(model.project.media.map(\.name), ["Z", "A"])
        let id = model.project.id
        let saved = try ProjectStore(root: store.root).open(id)
        XCTAssertEqual(saved.videoTracks.flatMap(\.clips).map(\.mediaID), model.project.media.map(\.id))
        model.undo()
        XCTAssertTrue(model.project.isEmpty)
        XCTAssertFalse(model.canUndo)
        model.redo()
        model.editorSeek(FrameRate.fps25.time(ofFrame: 10))
        model.splitAtPlayhead()
        let clips = model.project.videoTracks.flatMap(\.clips)
        XCTAssertEqual(clips.count, 3)
        model.select(try XCTUnwrap(clips.first).id)
        model.deleteSelection(ripple: true)
        XCTAssertTrue(model.saveNow())

        let fresh = ProjectStore(root: store.root)
        let edit = try fresh.open(id)
        XCTAssertTrue(edit.problems().isEmpty)
        XCTAssertEqual(edit.duration, FrameRate.fps25.time(ofFrame: 40))
        let reopened = EditorModel(project: edit, store: fresh, exportOnly: true)
        defer { reopened.release() }
        let job = reopened.export(settings: ExportSettings(audio: .none), to: root.appendingPathComponent("cut.mp4"))
        let url = try await job.finished()
        let movie = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        movie.requestedTimeToleranceBefore = .zero
        movie.requestedTimeToleranceAfter = .zero
        for (frame, expected) in [(Int64(14), SampleMedia.demoBlue), (15, SampleMedia.demoGreen)] {
            let image = try await movie.image(at: FrameRate.fps25.time(ofFrame: frame).cm).image
            XCTAssertEqual(image.width, 360)
            XCTAssertEqual(image.height, 640)
            try assertColor(image, x: 0.5, y: 0.5, near: expected, "frame \(frame) across the cut")
        }
    }

    func testDemoProjectBuilds() async throws {
        let store = makeStore()
        let project = try await SampleMedia.makeDemoProject(in: store)
        XCTAssertEqual(project.name, "Demo")
        XCTAssertEqual(project.problems(), [])
        XCTAssertEqual(project.duration, Time(seconds: 9))

        let built = try await build(project, in: store)
        XCTAssertEqual(built.duration, Time(seconds: 9))

        let instructions = built.videoComposition.instructions
        XCTAssertFalse(instructions.isEmpty)
        var cursor = Time.zero
        for instruction in instructions {
            XCTAssertEqual(Time(instruction.timeRange.start), cursor, "a hole or an overlap between instructions")
            XCTAssertGreaterThan(Time(instruction.timeRange.end), cursor)
            cursor = Time(instruction.timeRange.end)
        }
        XCTAssertEqual(cursor, Time(seconds: 9))
    }

    func testFramesAreComposited() async throws {
        let store = makeStore()
        let project = try await SampleMedia.makeDemoProject(in: store)
        let built = try await build(project, in: store)

        let first = try frame(of: built, at: 1)
        try assertColor(first, x: 0.5, y: 0.5, near: SampleMedia.demoRed, "middle at 1 s")

        let second = try frame(of: built, at: 3.5)
        try assertColor(second, x: 0.5, y: 0.5, near: SampleMedia.demoYellow, "middle at 3.5 s (the picture on top)")
        try assertColor(second, x: 0.08, y: 0.9, near: SampleMedia.demoGreen, "bottom left at 3.5 s")

        let third = try frame(of: built, at: 7)
        try assertColor(third, x: 0.5, y: 0.5, near: SampleMedia.demoBlue, "middle at 7 s")
    }

    func testGapIsBlack() async throws {
        let store = makeStore()
        let made = try makeSmallProject("Gap", in: store)
        var project = made.0
        let library = made.1
        let v1 = try firstVideoTrack(project)
        let file = root.appendingPathComponent("late.mp4")
        let orange: SampleMedia.RGB = (220, 120, 40)
        try await SampleMedia.makeVideo(at: file, width: 640, height: 360, seconds: 2, color: orange, marker: false)
        let item = try await library.importFile(at: file, name: "Late")
        project.media.append(item)
        try project.insert(media: item.id, inTrack: v1, at: Time(seconds: 2))
        XCTAssertEqual(project.duration.seconds, 4, accuracy: 0.04)

        let built = try await build(project, in: store)
        try assertColor(try frame(of: built, at: 1), x: 0.5, y: 0.5, near: (0, 0, 0), "the gap at 1 s")
        try assertColor(try frame(of: built, at: 3), x: 0.5, y: 0.5, near: orange, "the clip at 3 s")
    }

    func testPictureAloneShows() async throws {
        let store = makeStore()
        let made = try makeSmallProject("Picture", in: store)
        var project = made.0
        let library = made.1
        let v1 = try firstVideoTrack(project)
        let file = root.appendingPathComponent("picture.png")
        let teal: SampleMedia.RGB = (40, 170, 170)
        try SampleMedia.makeImage(at: file, width: 320, height: 180, color: teal)
        let item = try await library.importFile(at: file, name: "Picture")
        XCTAssertEqual(item.kind, .image)
        project.media.append(item)
        try project.insert(media: item.id, inTrack: v1, at: .zero)
        XCTAssertEqual(project.duration, Project.stillDuration)

        let built = try await build(project, in: store)
        try assertColor(try frame(of: built, at: 1), x: 0.5, y: 0.5, near: teal, "the picture at 1 s")
    }

    func testExport() async throws {
        let store = makeStore()
        let project = try await SampleMedia.makeDemoProject(in: store)
        let built = try await build(project, in: store)
        let url = root.appendingPathComponent("export.mp4")

        let exporter = Exporter()
        try await exporter.export(built, to: url)

        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 9, accuracy: 0.1)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let video = try XCTUnwrap(videoTracks.first, "no video track")
        let size = try await video.load(.naturalSize)
        XCTAssertEqual(size.width, 1280, accuracy: 0.5)
        XCTAssertEqual(size.height, 720, accuracy: 0.5)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertFalse(audio.isEmpty, "no audio track")
    }

    @MainActor
    func testAnimatedColourMatchesPreviewInEncodedMovieAfterSourceTrim() async throws {
        let store = makeStore()
        let (initial, library) = try makeSmallProject("Animated colour", in: store)
        let file = root.appendingPathComponent("green.mp4")
        try await SampleMedia.makeVideo(at: file, width: 640, height: 360, seconds: 2,
                                        color: SampleMedia.demoGreen, marker: false)
        let item = try await library.importFile(at: file, name: "Green")
        var project = initial
        project.media.append(item)
        // The colour keys live half a second later in the source than in the movie.
        let clip = Clip(mediaID: item.id, start: .zero, duration: Time(seconds: 1.5), sourceStart: Time(seconds: 0.5))
        project.tracks[0].clips = [clip]
        let times = [6, 21, 36].map { FrameRate.fps30.time(ofFrame: Int64($0)) }
        try project.setColorKeyframing(.saturation, true, of: clip.id, at: times[0])
        try project.setColorValue(.saturation, 0, of: clip.id, at: times[2])
        XCTAssertEqual(project.problems(), [])

        let model = EditorModel(project: project, store: store, exportOnly: true)
        defer { model.release() }
        await model.open()
        let built = try XCTUnwrap(CompositionBuilder.build(project, library: model.library, filler: model.filler,
                                                           media: .originals(model.library)))
        let preview = AVAssetImageGenerator(asset: built.composition)
        preview.videoComposition = built.videoComposition
        let job = model.export(settings: ExportSettings(codec: .h264, audio: .none),
                               to: root.appendingPathComponent("graded.mp4"))
        let url = try await job.finished()
        let movie = AVAssetImageGenerator(asset: AVURLAsset(url: url))

        var reference: [Int] = []
        for generator in [preview, movie] {
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            var chroma: [Int] = []
            for time in times {
                let image = try await generator.image(at: time.cm).image
                let pixel = try color(of: image, x: 0.5, y: 0.5)
                XCTAssertGreaterThan(pixel.g, 70, "A black frame must not count as grey")
                chroma.append(pixel.g - pixel.r)
            }
            XCTAssertGreaterThan(chroma[0], 90)
            XCTAssertGreaterThan(chroma[0] - chroma[1], 20)
            XCTAssertGreaterThan(chroma[1] - chroma[2], 20)
            XCTAssertLessThan(abs(chroma[2]), 12)
            // Allow for the extra 4:2:0 encode and decode on the movie path.
            for (expected, actual) in zip(reference, chroma) {
                XCTAssertLessThanOrEqual(abs(expected - actual), 24)
            }
            reference = chroma
        }
    }

    /// Stand in for moving lip landmarks with the left edge of a moving white
    /// square. Its right edge is an independent sharpness control in every frame.
    /// No real face, Vision result or microphone permission is required.
    @MainActor
    func testMovingMouthBlurInPreviewAndEncodedMovieWithSeparateRecorder() async throws {
        let store = makeStore()
        let (initial, library) = try makeSmallProject("Moving mouth", in: store)
        var project = initial
        let camera = root.appendingPathComponent("marker.mov")
        let recorder = root.appendingPathComponent("recorder.m4a")
        try await SampleMedia.makeVideo(at: camera, width: 640, height: 360, seconds: 0.5, color: (20, 20, 20))
        try SampleMedia.makeTone(at: recorder, seconds: 1)
        let picture = try await library.importFile(at: camera)
        let sound = try await library.importFile(at: recorder)
        project.media = [picture, sound]
        let rate = FrameRate.fps30
        func t(_ frame: Int64) -> Time { rate.time(ofFrame: frame) }
        let video = Clip(mediaID: picture.id, start: .zero, duration: t(9), sourceStart: t(3))
        let audio = Clip(mediaID: sound.id, start: .zero, duration: t(9), sourceStart: t(10))
        project.tracks = [Track(kind: .video, name: "Camera", clips: [video]),
                          Track(kind: .audio, name: "Recorder", clips: [audio])]
        try project.link([video.id, audio.id])

        // Recorder frames 12..<17 are edit frames 2..<7 and camera frames 5..<10.
        let phrase = TranscriptWord(text: "secret", start: t(12), duration: t(5))
        let file = Transcript(mediaID: sound.id, locale: "en", words: [phrase])
        let word = try XCTUnwrap(audio.timelineWords(file, trackID: project.audioTracks[0].id).first)
        let target = try XCTUnwrap(MouthBlur(project: project, word: word))
        XCTAssertEqual(target.source, TimeRange(start: t(5), end: t(10)))
        var observations = MouthBlur.Observations(target)
        // SampleMedia moves a 90-pixel square across 15 source frames. Each
        // step exceeds the blur radius, so a stale mask leaves a sharp edge.
        func left(_ frame: Int64) -> Double { (550 * Double(frame) / 14).rounded() }
        for i in Int64(5)..<10 {
            let face = CGRect(x: left(i) / 640 - 0.07, y: 0.83, width: 0.14, height: 0.15)
            let box = try XCTUnwrap(MouthBlur.lips(face: face, points: [
                CGPoint(x: 0.3, y: 0.1), CGPoint(x: 0.7, y: 0.1), CGPoint(x: 0.5, y: 0.5)
            ]))
            let sample = TimeRange(start: t(i), duration: rate.frame)
            XCTAssertTrue(observations.record(frame: sample, mouths: [box]))
        }
        try store.recordingReviews(project.id).rememberNew(
            [.init(picture, .picture): try XCTUnwrap(library.entry(picture.id)?.fileIdentity)], in: library.folder)
        try target.apply(XCTUnwrap(observations.path), to: &project)
        XCTAssertTrue(project.problems().isEmpty)
        let model = EditorModel(project: project, store: store, exportOnly: true)
        defer { model.release() }
        await model.open()
        let built = try XCTUnwrap(CompositionBuilder.build(project, library: model.library, filler: model.filler,
                                                           media: .originals(model.library)))
        let preview = AVAssetImageGenerator(asset: built.composition)
        preview.videoComposition = built.videoComposition
        let job = model.export(settings: ExportSettings(codec: .h264, audio: .none),
                               to: root.appendingPathComponent("redacted.mp4"))
        let url = try await job.finished()
        let movie = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        for (label, generator) in [("preview", preview), ("movie", movie)] {
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            for frame in Int64(0)..<9 {
                let image = try await generator.image(at: t(frame).cm).image
                let edge = left(frame + 3)
                let note = "\(label), frame \(frame)"
                // Compare adjacent eight-pixel patches across the boundary.
                func contrast(_ x: Double) throws -> Int {
                    let a = try color(of: image, x: (x - 4) / 640, y: 0.125)
                    let b = try color(of: image, x: (x + 4) / 640, y: 0.125)
                    return abs(b.r - a.r)
                }
                let sharp = try contrast(edge + 90)
                XCTAssertGreaterThan(sharp, 150, note)
                let tracked = try contrast(edge)
                if (2..<7).contains(frame) {
                    XCTAssertLessThan(tracked, sharp / 2, note)
                } else {
                    XCTAssertGreaterThan(tracked, 150, note)
                }
            }
        }
        // Adding Mirror *after* the censor used to create an uncovered
        // second mouth. The far edge remains a sharp reflected control.
        var reflected = project
        _ = try reflected.addEffect(.mirror, to: video.id)
        let second = try XCTUnwrap(CompositionBuilder.build(reflected, library: model.library, filler: model.filler,
                                                            media: .originals(model.library)))
        let mirror = AVAssetImageGenerator(asset: second.composition)
        mirror.videoComposition = second.videoComposition
        mirror.requestedTimeToleranceBefore = .zero
        mirror.requestedTimeToleranceAfter = .zero
        for frame in Int64(1)...2 {
            let image = try await mirror.image(at: t(frame).cm).image
            let edge = 640 - left(frame + 3)
            func contrast(_ x: Double) throws -> Int {
                let a = try color(of: image, x: (x - 4) / 640, y: 0.125)
                let b = try color(of: image, x: (x + 4) / 640, y: 0.125)
                return abs(b.r - a.r)
            }
            let sharp = try contrast(edge - 90)
            XCTAssertGreaterThan(sharp, 150)
            if frame == 1 { XCTAssertGreaterThan(try contrast(edge), 150) }
            else { XCTAssertLessThan(try contrast(edge), sharp / 2) }
        }
        try await verifyCensorRevision(model, audio: audio, video: video, file: file, word: word)
    }

    /// Reuse the linked recorder and tracked blur. A timing correction must not
    /// silently unmute old audio or discard stars and manually reviewable masks.
    @MainActor
    private func verifyCensorRevision(_ model: EditorModel, audio: Clip, video: Clip,
                                      file: Transcript, word: TimelineWord) async throws {
        let line = TimedCaption(text: word.text, range: word.range, words: Project.captionWords([word]))
        XCTAssertTrue(model.edit("Add captions") { _ = try $0.addCaptions(timed: [line]) })
        let reviewed = model.project
        let files = [audio.mediaID: file]
        try model.transcripts.saveDetected(files)
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let original = try XCTUnwrap(reviewed.censorHits(files, cleanup: cleanup).first)
        let muted = await model.autoCensor([original.id: .mute], cleanup: cleanup, pitch: 880, level: 0.5,
                                           blur: false, custom: [:], removing: [], reviewed: reviewed,
                                           reviewedFiles: files, sourceStreams: [:])
        guard muted else { return XCTFail(model.message ?? "Mute failed") }
        let protected = model.project
        XCTAssertEqual(protected.captionTracks.first?.clips.first?.title?.text, "s*****")
        var revised = file
        revised.words[0].start += FrameRate.fps30.frame
        let replacement = [audio.mediaID: revised]
        try model.transcripts.saveDetected(replacement)
        let stale = await model.autoCensor([original.id: .bleep], cleanup: cleanup, pitch: 880, level: 0.5,
                                           blur: false, custom: [:], removing: [], reviewed: protected,
                                           reviewedFiles: files, sourceStreams: [:])
        XCTAssertFalse(stale)
        XCTAssertEqual(model.project, protected)
        let hit = try XCTUnwrap(protected.censorHits(replacement, cleanup: cleanup).first)
        let prior = try XCTUnwrap(protected.previousCensors(replacement, cleanup: cleanup).first)
        let done = await model.autoCensor([hit.id: .bleep], cleanup: cleanup, pitch: 880, level: 0.5,
                                          blur: false, custom: [:], removing: [prior], reviewed: protected,
                                          reviewedFiles: replacement, sourceStreams: [:])
        guard done else { return XCTFail(model.message ?? "Replacement failed") }
        let updated = model.project
        let edits = try XCTUnwrap(updated.clip(audio.id)?.censors)
        XCTAssertEqual(edits.map(\.sound), [.bleep])
        XCTAssertEqual(edits.map(\.source), [revised.words[0].range])
        XCTAssertEqual(updated.captionTracks, protected.captionTracks)
        XCTAssertEqual(updated.clip(video.id)?.masks, reviewed.clip(video.id)?.masks)
        model.undo()
        XCTAssertEqual(model.project, protected)
        model.redo()
        XCTAssertEqual(model.project, updated)
    }

    func testSpeed() async throws {
        let store = makeStore()
        let made = try makeSmallProject("Speed", in: store)
        var project = made.0
        let library = made.1
        let v1 = try firstVideoTrack(project)
        let file = root.appendingPathComponent("fast.mp4")
        try await SampleMedia.makeVideo(at: file, width: 640, height: 360, seconds: 4, color: SampleMedia.demoBlue)
        let item = try await library.importFile(at: file, name: "Fast")
        project.media.append(item)
        let clip = try project.insert(media: item.id, inTrack: v1, at: .zero)
        XCTAssertEqual(clip.duration.seconds, 4, accuracy: 0.04)
        try project.setSpeed(clip.id, 2)
        XCTAssertEqual(project.duration.seconds, clip.duration.seconds / 2, accuracy: 0.04)
        XCTAssertEqual(project.problems(), [])

        let built = try await build(project, in: store)
        XCTAssertEqual(built.duration, project.duration)
        XCTAssertEqual(built.composition.duration.seconds, project.duration.seconds, accuracy: 0.04)
        // Twice as fast, it still shows the clip to its end.
        let late = try frame(of: built, at: 1.5)
        try assertColor(late, x: 0.5, y: 0.8, near: SampleMedia.demoBlue, "the fast clip at 1.5 s")
    }

    @MainActor
    func testPlayerEngine() async throws {
        let store = makeStore()
        let project = try await SampleMedia.makeDemoProject(in: store)
        let built = try await build(project, in: store)

        let engine = PlayerEngine()
        XCTAssertEqual(engine.duration, Time.zero)
        engine.seek(to: Time(seconds: 3))
        XCTAssertEqual(engine.time, Time.zero, "nothing loaded: nowhere to seek to")

        engine.load(built)
        XCTAssertEqual(engine.duration, Time(seconds: 9))
        XCTAssertEqual(engine.time, Time.zero)
        XCTAssertFalse(engine.isPlaying)

        engine.seek(to: Time(seconds: 4))
        XCTAssertEqual(engine.time, Time(seconds: 4))
        engine.seek(to: Time(seconds: 60))
        XCTAssertEqual(engine.time, engine.duration, "a seek past the end stops at the end")
        engine.seek(to: Time(seconds: -1))
        XCTAssertEqual(engine.time, Time.zero)
        engine.step(by: 3, frameRate: .fps30)
        XCTAssertEqual(engine.time, FrameRate.fps30.time(ofFrame: 3))
        engine.step(by: -1, frameRate: .fps30)
        XCTAssertEqual(engine.time, FrameRate.fps30.time(ofFrame: 2))

        // Of all those seeks the last one is where the player itself ends up. Waited for by looking, not by the
        // clock: a slow machine only takes longer.
        let target = FrameRate.fps30.time(ofFrame: 2).seconds
        var landed = false
        for _ in 0..<1200 where !landed {
            let now = engine.player.currentTime()
            if now.isNumeric, abs(now.seconds - target) < 0.01 {
                landed = true
            } else {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        XCTAssertTrue(landed, "the player never reached the last seek")
        XCTAssertFalse(engine.isPlaying)

        for rate in [FrameRate.fps30, .ntsc24, .ntsc30, .ntsc60] {
            let late = rate.time(ofFrame: 12) - Time(flicks: 1)
            for step in [-5, -1, 1, 5] {
                engine.seek(to: late)
                engine.step(by: step, frameRate: rate)
                XCTAssertEqual(engine.time, rate.time(ofFrame: 11 + Int64(step)))
            }
        }

        // The playhead is kept when the timeline is built again, and nothing is left when there is none.
        engine.seek(to: Time(seconds: 5))
        engine.load(built)
        XCTAssertEqual(engine.time, Time(seconds: 5))
        engine.load(nil)
        XCTAssertEqual(engine.duration, Time.zero)
        XCTAssertEqual(engine.time, Time.zero)
        XCTAssertFalse(engine.isPlaying)
    }
}
