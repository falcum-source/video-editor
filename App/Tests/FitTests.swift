import AVFoundation
import CoreGraphics
import EditorCore
import XCTest
@testable import Editor

/// Fit modes in the compositor and swapping only the drawing of a playing timeline.
final class FitTests: XCTestCase {
    func testFitModes() {
        let frame = CGSize(width: 1920, height: 1080)
        let picture = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        func base(_ fit: FitMode, original: CGFloat = 0) -> CGSize {
            Compositor.baseScale(picture, in: frame, fit, original: original)
        }
        XCTAssertEqual(base(.fit), CGSize(width: 1.08, height: 1.08))
        XCTAssertEqual(base(.fill), CGSize(width: 1.92, height: 1.92))
        XCTAssertEqual(base(.stretch), CGSize(width: 1.92, height: 1.08))
        // 500 file pixels wide in a 1920-wide project, drawn from a picture decoded 1000 wide.
        XCTAssertEqual(base(.original, original: 500.0 / 1920).width, 0.5, accuracy: 1e-9)
        XCTAssertEqual(base(.original), base(.fit), "an unknown size is drawn as fit")

        // Stretched, the picture covers the frame exactly.
        var t = ClipTransform(fit: .stretch)
        let covered = picture.applying(Compositor.placement(picture, in: frame, t))
        XCTAssertEqual(covered.width, 1920, accuracy: 1e-6)
        XCTAssertEqual(covered.height, 1080, accuracy: 1e-6)
        XCTAssertEqual(covered.midX, 960, accuracy: 1e-6)
        t.scale = 0.5
        XCTAssertEqual(picture.applying(Compositor.placement(picture, in: frame, t)).width, 960, accuracy: 1e-6)
    }

    func testDrawingIsSwappedWithoutANewItem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fit-tests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        var project = try await SampleMedia.makeDemoProject(in: store)
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        await library.open(project.media)
        let filler = await SampleMedia.filler()
        let engine = PlayerEngine()
        engine.load(CompositionBuilder.build(project, library: library, filler: filler))
        engine.seek(to: Time(seconds: 4))
        let item = engine.player.currentItem

        let clip = try XCTUnwrap(project.videoTracks.first?.clips.first)
        try project.adjust(clip.id) { $0.transform.scale = 2; $0.transform.fit = .fill; $0.volume = 0.5 }
        XCTAssertTrue(engine.update(try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: filler))))
        XCTAssertTrue(engine.player.currentItem === item, "the same item plays on")
        XCTAssertEqual(engine.time, Time(seconds: 4))

        // Timing changed: not swappable.
        try project.trimEnd(clip.id, to: clip.end - Time(seconds: 1))
        XCTAssertFalse(engine.update(try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: filler))))
        XCTAssertTrue(engine.player.currentItem === item)
    }

    @MainActor
    func testCaptionAndAudioEditsKeepItemUntilMediaRefreshOrDurationChange() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        let project = try await SampleMedia.makeDemoProject(in: store)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        model.player.previewQuality = .half
        await model.open()
        let player = model.player.player
        let item = try XCTUnwrap(player.currentItem)
        let sound = try XCTUnwrap(project.audioTracks.first?.clips.first)
        model.player.seek(to: Time(seconds: 1))
        let original = try XCTUnwrap(item.videoComposition)
        func captionEnd() -> Time? {
            item.videoComposition?.instructions.compactMap { $0 as? FrameInstruction }
                .flatMap { $0.layers }.first { $0.clip.title?.text == "Speech" }?.clip.end
        }
        XCTAssertNil(captionEnd())
        XCTAssertTrue(model.edit("Caption") { p in
            _ = try p.addCaptions([(text: "Speech", range: TimeRange(start: .zero, end: Time(seconds: 4)))])
        })
        XCTAssertTrue(item === player.currentItem)
        XCTAssertFalse(original === item.videoComposition)
        XCTAssertEqual(captionEnd(), Time(seconds: 4))
        let caption = try XCTUnwrap(model.project.captionTracks.first?.clips.first)
        let oldMix = try XCTUnwrap(item.audioMix)
        XCTAssertTrue(model.edit("Level") { p in try p.adjust(sound.id) { $0.volume = 0.5 } })
        XCTAssertFalse(oldMix === item.audioMix)
        XCTAssertTrue(model.edit("Retiming") { p in try p.trimEnd(caption.id, to: Time(seconds: 3)) })
        XCTAssertEqual(captionEnd(), Time(seconds: 3))
        model.undo()
        XCTAssertEqual(captionEnd(), Time(seconds: 4))
        XCTAssertTrue(item === player.currentItem)
        XCTAssertEqual(model.player.time, Time(seconds: 1))
        XCTAssertEqual(item.videoComposition?.renderSize, CGSize(width: 640, height: 360))
        XCTAssertEqual(model.player.duration, project.duration)

        model.reloadPreview()
        let reopened = try XCTUnwrap(player.currentItem)
        XCTAssertFalse(item === reopened, "Explicit media refresh reopens even unchanged URLs")
        let end = project.duration + Time(seconds: 1)
        XCTAssertTrue(model.edit("Extend") { p in
            _ = try p.addCaptions([(text: "Tail", range: TimeRange(start: project.duration, end: end))])
        })
        XCTAssertFalse(reopened === player.currentItem)
        XCTAssertEqual(model.player.duration, end)
    }

    /// An edit that only changes how clips are drawn (not a drag) keeps the player's item too; one that moves
    /// clips in time gets a new one.
    func testDrawingEditKeepsThePlayerItem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fit-tests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let project = try await SampleMedia.makeDemoProject(in: store)
        let model = await MainActor.run { EditorModel(project: project, store: store) }
        await model.open()
        await MainActor.run {
            let item = model.player.player.currentItem
            XCTAssertNotNil(item)
            guard let clip = model.project.videoTracks.first?.clips.first else { return XCTFail("no clip") }
            XCTAssertTrue(model.edit("Colour") { p in try p.adjust(clip.id) { c in c.color.saturation = 0.5 } })
            XCTAssertTrue(model.player.player.currentItem === item, "a colour change swaps only the drawing")
            XCTAssertTrue(model.edit("Trim") { p in try p.trimEnd(clip.id, to: clip.end - Time(seconds: 1)) })
            XCTAssertFalse(model.player.player.currentItem === item, "a trim loads the new timeline")
        }
    }
}
