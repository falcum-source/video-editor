import CoreImage
import EditorCore
import XCTest
@testable import Editor

final class AutoToneTests: XCTestCase {
    func testSampleIgnoresPaddingAndTransparentPixelsAndRecoversStraightBGRA() {
        let row: [UInt8] = [72, 60, 48, 120, 0, 0, 0, 0, 255, 255, 255, 255]
        let frame = FramePixels(width: 2, height: 2, bytesPerRow: 12, layout: .bgra, bytes: row + row)
        let expected = AutoTone.suggest(FrameColorStats.measure([SIMD3(0.4, 0.5, 0.6)]))
        XCTAssertGreaterThan(expected.temperature, 0)
        XCTAssertEqual(AutoToneSample.suggest(frame), expected)
        XCTAssertNil(AutoToneSample.suggest(FramePixels(width: 1, height: 1, bytes: [0, 0, 0, 0])))
        XCTAssertNil(AutoToneSample.suggest(FramePixels(width: 2, height: 2, bytes: row)))
    }

    func testDarkDisplayBytesReachTheExposureLimit() throws {
        let frame = FramePixels(width: 1, height: 1, layout: .rgba, bytes: [48, 48, 48, 255])
        let tone = try XCTUnwrap(AutoToneSample.suggest(frame))
        XCTAssertEqual(tone.exposure, 2)
    }

    @MainActor
    func testAutoToneReadsTheUncorrectedPictureAndUndoesAllChangesTogether() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var project = try store.create(name: "Still")
        let item = MediaItem(name: "Dark", kind: .image, fileName: "dark.png", duration: .zero,
                             width: 256, height: 144)
        let url = store.mediaFolder(project.id).appendingPathComponent(item.fileName)
        try SampleMedia.makeImage(at: url, width: item.width, height: item.height, color: (48, 48, 48))
        // The PNG stores sRGB. Read one pixel of the uniform original in the grade's
        // Rec. 709 display space, independently of the clip, its LUT and its keyframes.
        let original = try XCTUnwrap(CIImage(contentsOf: url))
        let display = try XCTUnwrap(CGColorSpace(name: CGColorSpace.itur_709))
        var pixel = [UInt8](repeating: 0, count: 4)
        pixel.withUnsafeMutableBytes { bytes in
            ColorFrames.context.render(original, toBitmap: bytes.baseAddress!, rowBytes: 4,
                                       bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                                       format: .RGBA8, colorSpace: display)
        }
        let rgb = SIMD3(Double(pixel[0]), Double(pixel[1]), Double(pixel[2])) / 255
        let expected = AutoTone.suggest(FrameColorStats.measure([rgb]))
        XCTAssertGreaterThan(expected.exposure, 0)
        project.media = [item]
        let clip = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        try project.setColorValue(.exposure, 3, of: clip.id, at: nil)
        try project.setColorKeyframing(.exposure, true, of: clip.id, at: .zero)
        try project.setColorValue(.exposure, -1, of: clip.id, at: Time(seconds: 1))
        try project.setColorValue(.saturation, 0.75, of: clip.id, at: nil)
        try project.setLUT(.builtIn(.warmFilm), of: clip.id)
        let model = EditorModel(project: project, store: store, exportOnly: true)
        defer { model.release() }
        model.selection = clip.id
        let applied = await model.autoTone()
        XCTAssertTrue(applied, model.message ?? "No suggestion")
        let color = try XCTUnwrap(model.selectedClip?.color)
        XCTAssertEqual(color.exposure, 3, "Keep the underlying value when exposure is animated")
        XCTAssertEqual(color.keyframes[.exposure]?.map(\.value), [expected.exposure, -1],
                       "Measure the original dark still at the playhead")
        XCTAssertEqual(color.contrast, expected.contrast)
        XCTAssertEqual(color.grade.tone.blacks, expected.blacks)
        XCTAssertEqual(color.grade.tone.whites, expected.whites)
        XCTAssertEqual(color.temperature, expected.temperature)
        XCTAssertEqual(color.tint, expected.tint)
        XCTAssertGreaterThan(color.contrast, 1)
        XCTAssertLessThan(color.grade.tone.blacks, 0)
        XCTAssertEqual(color.saturation, 0.75)
        XCTAssertEqual(color.lut?.builtInLook, .warmFilm)
        XCTAssertEqual(model.undoName, "Auto tone")
        model.undo()
        XCTAssertEqual(model.project, project)
        XCTAssertFalse(model.canUndo)
    }

    @MainActor
    func testOffClipPlayheadKeysOnlyAnimatedChannelsAtTheReversedSourceMidpoint() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var project = Project(name: "Reverse")
        project.settings.frameRate = .fps30
        let item = MediaItem(name: "Shot", kind: .video, fileName: "shot.mov", duration: Time(seconds: 8))
        project.media = [item]
        var clip = Clip(mediaID: item.id, start: Time(seconds: 5), duration: Time(seconds: 2),
                        sourceStart: Time(seconds: 1), speed: 2)
        clip.reversed = true
        let video = try XCTUnwrap(project.tracks.firstIndex { $0.kind == .video })
        project.tracks[video].clips = [clip]
        for parameter in [ColorParameter.exposure, .whites, .vibrance] {
            try project.setColorKeyframing(parameter, true, of: clip.id, at: clip.start)
        }
        let model = EditorModel(project: project, store: ProjectStore(root: root), exportOnly: true)
        defer { model.release() }
        model.selection = clip.id
        let tone = AutoTone(exposure: 1.3, contrast: 1.1, whites: -0.2, blacks: 0.3, temperature: 0.1, tint: -0.1)
        let applied = await model.autoTone { shot, snapshot, time in
            XCTAssertEqual(shot.id, clip.id)
            XCTAssertEqual(snapshot, project)
            XCTAssertEqual(time, Time(seconds: 6))
            return tone
        }
        XCTAssertTrue(applied)
        let color = try XCTUnwrap(model.selectedClip?.color)
        XCTAssertEqual(color.keyframes[.exposure]?.map(\.time), [Time(seconds: 3), Time(seconds: 5)])
        XCTAssertEqual(color.keyframes[.exposure]?.map(\.value), [tone.exposure, 0])
        XCTAssertEqual(color.keyframes[.whites]?.map(\.value), [tone.whites, 0])
        XCTAssertEqual(color.keyframes[.vibrance], project.clip(clip.id)?.color.keyframes[.vibrance])
        XCTAssertNil(color.keyframes[.contrast])
        XCTAssertEqual(color.contrast, tone.contrast)
        XCTAssertEqual(color.grade.tone.blacks, tone.blacks)
        XCTAssertEqual(color.temperature, tone.temperature)
        XCTAssertEqual(color.tint, tone.tint)
        model.undo()
        XCTAssertEqual(model.project, project)
        XCTAssertFalse(model.canUndo)

        let stale = await model.autoTone { _, _, _ in
            model.selection = nil
            return tone
        }
        XCTAssertFalse(stale)
        XCTAssertEqual(model.project, project)
        XCTAssertFalse(model.canUndo)
    }
}
