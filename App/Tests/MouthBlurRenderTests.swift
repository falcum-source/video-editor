import AVFoundation
import CoreGraphics
import EditorCore
import XCTest
@testable import Editor

/// A synthetic edge travels farther than the mask radius every frame. The far
/// edge of the same square must stay sharp, even on a hold or at a cut.
final class MouthBlurRenderTests: XCTestCase {
    private func time(_ frame: Int64) -> Time { FrameRate.fps30.time(ofFrame: frame) }
    private func left(_ frame: Int64) -> Double { (550 * Double(frame) / 14).rounded() }

    // Source 2..<12, trimmed to 3..<12 and played backwards. Freeze inserts
    // three extra copies before the first protected picture, splitting the clip.
    private let frames: [Int64] = [11, 10, 9, 9, 9, 9, 8, 7, 6, 5, 4, 3]

    private func edited(_ initial: Project, item: MediaItem, url: URL) throws -> Project {
        var project = initial
        project.media = [item]
        var clip = Clip(mediaID: item.id, start: .zero, duration: time(10), sourceStart: time(2))
        clip.transform = ClipTransform(rotation: 90, fit: .fit)
        var crop = Effect(kind: .crop)
        crop.parameters["top"]?.value = 0.05
        clip.effects = [crop]
        let track = Track(kind: .video, name: "Camera", clips: [clip])
        project.tracks = [track]
        let phrase = TranscriptWord(text: "secret", start: time(5), duration: time(5))
        let file = Transcript(mediaID: item.id, locale: "en", words: [phrase])
        let word = try XCTUnwrap(clip.timelineWords(file, trackID: track.id).first)
        let target = try XCTUnwrap(MouthBlur(project: project, word: word))
        var observations = MouthBlur.Observations(target)
        for frame in Int64(5)..<10 {
            let box = PictureBox(centerX: left(frame) / 640 - 0.5, centerY: -0.375,
                                 width: 0.055, height: 0.08)
            let range = TimeRange(start: time(frame), duration: time(1))
            XCTAssertTrue(observations.record(frame: range, mouths: [box]))
        }
        let path = try XCTUnwrap(observations.path)
        let maskID = try target.apply(path, to: &project)
        let revision = try XCTUnwrap(MediaFileIdentity.readOnWorker(url))
        var cache = MouthMaskCache()
        cache.remember(maskID, target: target, path: path, clip: try XCTUnwrap(project.clip(clip.id)),
                       url: url, revision: revision)
        _ = try project.trimStart(clip.id, to: time(1))
        let short = try XCTUnwrap(project.clip(clip.id))
        _ = try project.setReversed(clip.id, true)
        XCTAssertEqual(cache.align(from: short, to: clip.id, in: &project, url: url, revision: revision), 1)
        let backward = try XCTUnwrap(project.clip(clip.id))
        let still = try project.freezeFrame(at: time(3), duration: time(3), in: clip.id)
        XCTAssertEqual(still.sourceStart, time(9))
        XCTAssertEqual(cache.align(from: backward, to: still.id, in: &project, url: url, revision: revision), 1)
        XCTAssertTrue(project.problems().isEmpty)
        return project
    }

    /// Independently check the saved keys at the presentation boundaries.
    /// The scan cache no longer exists when either preview or export opens.
    private func checkTiming(_ project: Project) throws {
        let lane = try XCTUnwrap(project.videoTracks.first)
        XCTAssertEqual(lane.clips.count, 3)
        for (i, frame) in frames.enumerated() {
            let cursor = time(Int64(i + 1))
            let clip = try XCTUnwrap(lane.clip(at: cursor))
            let source = clip.sourceTime(at: cursor)
            XCTAssertEqual(source, time(frame + (clip.reversed ? 1 : 0)))
            let mask = try XCTUnwrap(clip.masks.first)
            let covered = mask.coverage(x: left(frame), y: 45, pictureWidth: 640, pictureHeight: 360, at: source)
            XCTAssertEqual(covered, (5..<10).contains(frame) ? 1 : 0, "Frame \(i)")
            XCTAssertEqual(mask.coverage(x: left(frame) + 90, y: 45, pictureWidth: 640,
                                         pictureHeight: 360, at: source), 0)
        }
    }

    func testChangingDirectionWithoutLinkedAudioStillWarnsAboutVisibleMasks() throws {
        let initial = Project(name: "Unlinked", settings: .init(width: 640, height: 640, frameRate: .fps30))
        let item = MediaItem(name: "Edge", kind: .video, fileName: "edge.mov", duration: time(15),
                             width: 640, height: 360, frameRate: .fps30)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let project = try edited(initial, item: item, url: url)
        var restored = try ProjectFile.decode(ProjectFile.encode(project))
        let shot = try XCTUnwrap(restored.videoTracks.first?.clips.last)
        // A saved reverse mask starts one flick after the boundary. Without
        // the original scan, silently applying it forwards misses frame five.
        let forward = try restored.setReversed(shot.id, false)
        let displayed = forward.sourceTime(at: forward.timelineTime(atSource: time(5)))
        XCTAssertEqual(displayed, time(5))
        XCTAssertEqual(forward.masks, shot.masks)
        XCTAssertEqual(forward.masks.first?.value(.opacity, at: displayed), 0)
        XCTAssertTrue(MouthBlur.reversalWarning(in: restored, clipID: shot.id)?.contains("tracked blur") == true)
        let mask = try XCTUnwrap(shot.masks.first)
        var cutting = restored
        try cutting.updateMask(mask.id, in: shot.id) { $0.mode = .cut }
        XCTAssertNil(MouthBlur.reversalWarning(in: cutting, clipID: shot.id))
        let at = try XCTUnwrap(restored.locate(shot.id))
        restored.tracks[at.track].clips[at.clip].masks[0].opacity = Animatable(value: 0)
        XCTAssertNil(MouthBlur.reversalWarning(in: restored, clipID: shot.id))
    }

    @MainActor
    func testRotatedCropAfterReversedFreezeAndReopenInPreviewAndExport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let settings = ProjectSettings(width: 640, height: 640, frameRate: .fps30)
        let initial = try store.create(name: "Held mouth", settings: settings)
        let file = root.appendingPathComponent("edge.mov")
        try await SampleMedia.makeVideo(at: file, width: 640, height: 360, seconds: 0.5, color: (20, 20, 20))
        let library = MediaLibrary(folder: store.mediaFolder(initial.id))
        let item = try await library.importFile(at: file)
        try store.recordingReviews(initial.id).rememberNew(
            [.init(item, .picture): try XCTUnwrap(library.entry(item.id)?.fileIdentity)], in: library.folder)
        let project = try edited(initial, item: item, url: library.url(item))
        try store.save(project)
        let disk = ProjectStore(root: store.root)
        let restored = try disk.open(initial.id)
        try checkTiming(restored)
        let model = EditorModel(project: restored, store: disk, exportOnly: true)
        defer { model.release() }
        await model.open()
        await model.waitForReversedMedia()
        XCTAssertNotNil(model.library.reversed.entry(item.id)?.video)
        let built = try XCTUnwrap(CompositionBuilder.build(restored, library: model.library, filler: model.filler,
                                                           media: .originals(model.library)))
        let preview = AVAssetImageGenerator(asset: built.composition)
        preview.videoComposition = built.videoComposition
        let job = model.export(settings: ExportSettings(codec: .h264, audio: .none),
                               to: root.appendingPathComponent("result.mp4"))
        let output = try await job.finished()
        let movie = AVAssetImageGenerator(asset: AVURLAsset(url: output))
        for (label, generator) in [("preview", preview), ("movie", movie)] {
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            for (i, frame) in frames.enumerated() {
                let image = try await generator.image(at: time(Int64(i + 1)).cm).image
                let note = "\(label), timeline frame \(i + 1), source \(frame)"
                let edge = Int(left(frame))
                // Fit preserves 640×360 inside the square. A clockwise quarter
                // turn puts the old scanline y=45 at x=455 and source x at y.
                func contrast(_ y: Int) throws -> Int {
                    let above = try red(image, x: 455, y: y - 4)
                    let below = try red(image, x: 455, y: y + 4)
                    return abs(above - below)
                }
                let control = try contrast(edge + 90)
                XCTAssertGreaterThan(control, 150, note)
                let target = try contrast(edge)
                if (5..<10).contains(frame) {
                    XCTAssertLessThan(target, control / 2, note)
                } else {
                    XCTAssertGreaterThan(target, 150, note)
                }
                // The cropped top 18 source rows must stay hidden after rotation.
                XCTAssertLessThan(try red(image, x: 494, y: edge + 45), 40, note)
            }
        }
    }

    private func red(_ image: CGImage, x: Int, y: Int) throws -> Int {
        let patch = try XCTUnwrap(image.cropping(to: CGRect(x: x - 4, y: y - 4, width: 8, height: 8)))
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                              bytesPerRow: 4, space: space,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.interpolationQuality = .medium
        context.draw(patch, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Int(try XCTUnwrap(context.data).load(as: UInt8.self))
    }
}
