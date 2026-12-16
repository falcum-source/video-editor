import CoreImage
import EditorCore
import XCTest
@testable import Editor

final class SubjectStillTests: XCTestCase {
    private let extent = CGRect(x: 0, y: 0, width: 64, height: 32)
    private let rgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private func cutout() throws -> CGImage {
        let red = CIImage(color: CIColor(red: 1, green: 0, blue: 0, alpha: 0.5)).cropped(to: extent)
        let image = try XCTUnwrap(ColorFrames.context.createCGImage(red, from: extent, format: .RGBA8, colorSpace: rgb))
        let black = CIImage(color: .black).cropped(to: extent)
        let white = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 16, width: 32, height: 16))
        XCTAssertThrowsError(try SubjectStillScan.cut(image, mask: white))
        return try SubjectStillScan.cut(image, mask: white.composited(over: black))
    }

    private func checkAlpha(_ image: CGImage) {
        let picture = CIImage(cgImage: image)
        XCTAssertEqual(picture.extent, extent)
        for (x, y, expected) in [(8, 24, 128), (8, 8, 0), (48, 24, 0), (48, 8, 0)] {
            var rgba = [UInt8](repeating: 0, count: 4)
            rgba.withUnsafeMutableBytes { bytes in
                ColorFrames.context.render(picture, toBitmap: bytes.baseAddress!, rowBytes: 4,
                                           bounds: CGRect(x: x, y: y, width: 1, height: 1),
                                           format: .RGBA8, colorSpace: rgb)
            }
            XCTAssertLessThanOrEqual(abs(Int(rgba[0]) - expected), 2)
            XCTAssertLessThanOrEqual(rgba[1], 1)
            XCTAssertLessThanOrEqual(rgba[2], 1)
            XCTAssertLessThanOrEqual(abs(Int(rgba[3]) - expected), 2)
        }
    }

    func testCoverageKeepsSourceAlphaAndOrientation() throws {
        checkAlpha(try cutout())
    }

    @MainActor
    func testReviewedPNGOnlyAddsMediaAndRejectsCancellationOrReplacedOriginal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var project = try store.create(name: "Cutout")
        let item = MediaItem(name: "Sample", kind: .image, fileName: "original.png", duration: .zero,
                             width: 64, height: 32)
        let url = store.mediaFolder(project.id).appendingPathComponent(item.fileName)
        try SampleMedia.makeImage(at: url, width: 64, height: 32, color: (128, 64, 32))
        project.media = [item]
        let clip = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.release() }
        await model.open()
        model.selection = clip.id
        let source = try await model.subjectStillSource(clip, at: .zero)
        let image = try cutout()
        let original = try Data(contentsOf: url)
        let cancelled = Task { @MainActor in
            try await model.addSubjectStill(image, source: source)
        }
        cancelled.cancel()
        _ = try? await cancelled.value
        XCTAssertEqual(model.rootProject.media.count, 1)
        model.selection = nil
        XCTAssertFalse(source.current(in: model))
        model.selection = clip.id
        let saved = try await model.addSubjectStill(image, source: source)
        XCTAssertTrue(saved)
        XCTAssertEqual(model.rootProject.tracks, project.tracks)
        XCTAssertEqual(model.rootProject.media.count, 2)
        XCTAssertEqual(model.selection, clip.id)
        XCTAssertEqual(model.undoName, "Add cutout")
        XCTAssertEqual(try Data(contentsOf: url), original)
        let added = try XCTUnwrap(model.rootProject.media.last)
        XCTAssertEqual(added.kind, .image)
        checkAlpha(try XCTUnwrap(StillImage.decode(model.library.url(added), side: 64)))
        model.undo()
        XCTAssertEqual(model.rootProject.media.count, 1)
        try original.write(to: url, options: .atomic)
        do {
            _ = try await model.addSubjectStill(image, source: source)
            XCTFail("An old review survived a same-path replacement")
        } catch SubjectStillError.changed {}
        XCTAssertEqual(model.rootProject.media.count, 1)
    }
}
