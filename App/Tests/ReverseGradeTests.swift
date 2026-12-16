import AVFoundation
import EditorCore
import XCTest
@testable import Editor

final class ReverseGradeTests: XCTestCase {
    func testOriginalPictureSelectionTracksReversedSpeedRampBoundaries() {
        let duration = Time(seconds: 2)
        var clip = Clip(mediaID: UUID(), start: Time(seconds: 4), duration: duration)
        clip.speedRamp = [SpeedKey(time: .zero, speed: 0.5, easing: .linear),
                          SpeedKey(time: duration, speed: 1.5, easing: .linear)]
        let rate = FrameRate.fps30
        for reversed in [false, true] {
            clip.reversed = reversed
            let first = clip.sourceTime(at: clip.start)
            let middle = clip.sourceTime(at: clip.start + Time(seconds: 1))
            XCTAssertEqual(rate.frameIndex(at: ColorFrames.sampleTime(first, duration: duration, reversed: reversed)),
                           reversed ? 59 : 0)
            XCTAssertEqual(rate.frameIndex(at: ColorFrames.sampleTime(middle, duration: duration, reversed: reversed)),
                           reversed ? 37 : 22)
        }
        XCTAssertEqual(rate.frameIndex(at: ColorFrames.sampleTime(Time(seconds: 1), duration: duration, reversed: true)), 29)
        XCTAssertEqual(rate.frameIndex(at: ColorFrames.sampleTime(Time(seconds: 1), duration: duration, reversed: false)), 30)
    }

    @MainActor
    func testNestedReversePreparesOriginalAndRejectsRoughExport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        var project = try store.create(name: "Reverse", settings: ProjectSettings(width: 640, height: 360, frameRate: .fps30))
        let file = root.appendingPathComponent("square.mp4")
        try await SampleMedia.makeVideo(at: file, width: 320, height: 180, seconds: 0.5, color: SampleMedia.demoBlue)
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let item = try await library.importFile(at: file)
        project.media.append(item)
        let track = try XCTUnwrap(project.videoTracks.first)
        let clip = try project.insert(media: item.id, inTrack: track.id, at: .zero)
        let reverse = try project.setReversed(clip.id, true)
        let pixels = await ColorFrames.pixels(of: reverse, in: project, library: library, at: reverse.start, color: .identity)
        XCTAssertNotNil(pixels, "Auto colour must be able to read the opening reverse frame")
        _ = try project.nest(clipIDs: [clip.id], name: "Inside")
        let model = EditorModel(project: project, store: store, exportOnly: true)
        defer { model.release() }
        await model.open()
        await model.waitForReversedMedia()
        XCTAssertNotNil(model.library.reversed.entry(item.id)?.video)
        XCTAssertNil(model.player.player.currentItem)
        XCTAssertEqual(model.performance.lastBuildMilliseconds, 0)
        model.performance.onMemoryWarning?()
        XCTAssertNil(model.loadedRenderCache)
        XCTAssertNil(model.player.player.currentItem)
        XCTAssertNoThrow(try model.validateExportSources(project, range: clip.range, video: true, audio: false))
        model.library.reversed.forget(item.id)
        XCTAssertThrowsError(try model.validateExportSources(project, range: clip.range, video: true, audio: false))

        let editor = EditorModel(project: project, store: store)
        await editor.open()
        await editor.waitForReversedMedia()
        XCTAssertNotNil(editor.player.player.currentItem)
        editor.release()
        editor.rebuildPlayer()
        XCTAssertNil(editor.player.player.currentItem)
    }
}
