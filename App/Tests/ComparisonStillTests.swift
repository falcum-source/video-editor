import AVFoundation
import CoreGraphics
import EditorCore
import XCTest
@testable import Editor

final class ComparisonStillTests: XCTestCase {
    private func pixel(_ image: CGImage, x: Int) throws -> [UInt8] {
        let area = CGRect(x: x, y: image.height / 2, width: 4, height: 4)
        let patch = try XCTUnwrap(image.cropping(to: area))
        var bytes = [UInt8](repeating: 0, count: 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                                  bytesPerRow: 4, space: space,
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(patch, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return bytes
    }

    @MainActor
    func testPhotoAndVideoBeforeAreSeparateFromProgramAndNeverEditOrSeek() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let settings = ProjectSettings(width: 640, height: 360, frameRate: .fps30)
        var project = try store.create(name: "Compare", settings: settings)
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let photo = root.appendingPathComponent("red.png")
        let movie = root.appendingPathComponent("red.mov")
        try SampleMedia.makeImage(at: photo, width: 320, height: 180, color: SampleMedia.demoRed)
        try await SampleMedia.makeVideo(at: movie, width: 640, height: 360, seconds: 1,
                                        color: SampleMedia.demoRed, marker: false)
        let image = try await library.importFile(at: photo)
        let video = try await library.importFile(at: movie)
        project.media = [image, video]
        var crop = Effect(kind: .crop)
        crop.parameters["left"]?.value = 0.25
        let colour = ColorAdjustment(lut: .builtIn(.blackAndWhite, intensity: 1))
        for item in project.media {
            let clip = Clip(mediaID: item.id, start: project.duration, duration: Time(seconds: 1),
                            color: colour, effects: [crop])
            project.tracks[0].clips.append(clip)
        }
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        await model.open()
        await model.fillMediaDetails()
        await model.fillAudioStreams()
        for clip in project.tracks[0].clips {
            model.selection = clip.id
            model.player.seek(to: clip.start + Time(seconds: 0.5))
            let originalTime = model.player.time
            let originalItem = try XCTUnwrap(model.player.player.currentItem)
            let selected = model.selectedClip
            let plain = try XCTUnwrap(model.comparisonRequest(source: .withoutColour))
            let raw = try XCTUnwrap(model.comparisonRequest(source: .original))
            let before = try await model.comparisonStill(plain)
            let full = try await model.comparisonStill(raw)
            XCTAssertEqual(before.width, 640)
            XCTAssertEqual(before.height, 360)
            XCTAssertNotNil(before.colorSpace)
            XCTAssertLessThan(try pixel(before, x: 50)[0], 30)
            XCTAssertGreaterThan(try pixel(full, x: 50)[0], 135)
            let center = try pixel(before, x: 320)
            XCTAssertGreaterThan(Int(center[0]) - Int(center[1]), 80)
            XCTAssertEqual(model.selectedClip, selected)
            XCTAssertEqual(model.player.time, originalTime)
            XCTAssertTrue(model.player.player.currentItem === originalItem)
            XCTAssertFalse(model.player.isPlaying)
            XCTAssertFalse(model.canUndo)
            model.player.seek(to: clip.start)
            do { _ = try await model.comparisonStill(plain); XCTFail("Accepted an old clock") }
            catch is CancellationError {}
        }
        model.selection = project.tracks[0].clips[0].id
        model.player.seek(to: .zero)
        let stale = try XCTUnwrap(model.comparisonRequest(source: .original))
        try SampleMedia.makeImage(at: model.library.url(image), width: 320, height: 180, color: SampleMedia.demoBlue)
        do { _ = try await model.comparisonStill(stale); XCTFail("Accepted a replaced file") }
        catch ComparisonError.sourceChanged {}
    }
}
