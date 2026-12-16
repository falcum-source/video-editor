import AVFoundation
import CoreImage
import EditorCore
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Editor

final class SubjectStillProgramTests: XCTestCase {
    private func pixel(_ image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        // CGImage crops are measured down from the top, as the user taps.
        let patch = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        var rgb = [UInt8](repeating: 0, count: 4)
        rgb.withUnsafeMutableBytes { bytes in
            ColorFrames.context.render(CIImage(cgImage: patch), toBitmap: bytes.baseAddress!, rowBytes: 4,
                                       bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8,
                                       colorSpace: CGColorSpaceCreateDeviceRGB())
        }
        return rgb
    }

    func testClockwisePhotoMatteStaysUprightOverAnotherClipInProgramAndExport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(folder: root.appendingPathComponent("Media"))
        let horizontal = CGRect(x: 0, y: 0, width: 320, height: 180)
        // Red in the lower-left (Core Image y-up). EXIF 6 puts it at upper-left.
        let red = CIImage(color: CIColor(red: 1, green: 0, blue: 0))
            .cropped(to: CGRect(x: 0, y: 0, width: 160, height: 90))
        let scene = red.composited(over: CIImage(color: .black).cropped(to: horizontal))
        let raw = try XCTUnwrap(ColorFrames.context.createCGImage(scene, from: horizontal))
        let jpeg = root.appendingPathComponent("turned.jpeg")
        let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(jpeg as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, raw, [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        let photo = try await library.importFile(at: jpeg)
        let frame = try XCTUnwrap(StillImage.decode(library.url(photo), side: SubjectStillPolicy.side))
        XCTAssertEqual(frame.width, 180)
        XCTAssertEqual(frame.height, 320)
        XCTAssertGreaterThan(try pixel(frame, x: 45, y: 80)[0], 200)

        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 180, 320, kCVPixelFormatType_OneComponent8,
                                         nil, &buffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        let matte = try XCTUnwrap(buffer)
        try fillTopLeft(matte)
        let cut = try SubjectStillScan.cut(frame, buffer: matte)
        XCTAssertGreaterThan(try pixel(cut, x: 45, y: 80)[3], 245)
        XCTAssertLessThan(try pixel(cut, x: 45, y: 240)[3], 5)
        let png = root.appendingPathComponent("subject.png")
        try StillRenderer.write(cut, format: .png, quality: 1, to: png)
        let subject = try await library.importFile(at: png)
        let blue = root.appendingPathComponent("blue.png")
        try SampleMedia.makeImage(at: blue, width: 180, height: 320, color: (20, 20, 225))
        let back = try await library.importFile(at: blue)

        var project = Project(name: "Turned", settings: .init(width: 180, height: 320, frameRate: .fps30))
        project.media = [back, subject]
        _ = try project.insert(media: back.id, inTrack: project.videoTracks[0].id, at: .zero)
        let upper = project.addTrack(.video)
        _ = try project.insert(media: subject.id, inTrack: upper, at: .zero)
        let filler = await SampleMedia.filler()
        for preview in [true, false] {
            let built = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: filler,
                                                               media: preview ? .originals(library) : nil))
            let generator = AVAssetImageGenerator(asset: built.composition)
            generator.videoComposition = built.videoComposition
            let image = try await generator.image(at: Time(seconds: 1).cm).image
            XCTAssertEqual(image.width, 180)
            XCTAssertEqual(image.height, 320)
            let top = try pixel(image, x: 45, y: 80)
            XCTAssertGreaterThan(top[0], 180)
            XCTAssertLessThan(top[2], 60)
            for (x, y) in [(45, 240), (135, 80), (135, 240)] {
                let through = try pixel(image, x: x, y: y)
                XCTAssertGreaterThan(through[2], 165)
                XCTAssertLessThan(through[0], 60)
            }
        }
    }

    private func fillTopLeft(_ buffer: CVPixelBuffer) throws {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw SubjectStillError.failed }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<320 {
            for x in 0..<180 { bytes[y * stride + x] = x < 90 && y < 160 ? 255 : 0 }
        }
    }

    #if DEBUG
    func testOriginalForegroundRequestOnDevice() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Foreground instance detection needs a supported device. Simulator UI checks use synthetic labels.")
        #else
        XCTAssertFalse(SubjectStillDemo.enabled)
        let photo = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: photo) }
        try StillRenderer.write(SubjectStillDemo.image(), format: .png, quality: 1, to: photo)
        let revision = try XCTUnwrap(MediaFileIdentity.readOnWorker(photo))
        let item = MediaItem(name: "Detector", kind: .image, fileName: photo.lastPathComponent, duration: .zero,
                             width: 640, height: 360)
        let clip = Clip(mediaID: item.id, start: .zero, duration: Time(seconds: 1))
        let source = SubjectStillSource(projectID: UUID(), path: [], clip: clip, item: item, time: .zero,
                                        url: photo, revision: revision, load: nil)
        let scan = SubjectStillScan()
        let map: SubjectStillMap
        do {
            map = try await scan.scan(source).1
        } catch SubjectStillError.empty {
            throw XCTSkip("This Vision revision returned no subject on synthetic artwork.")
        }
        let choice = try XCTUnwrap(map.choices.first)
        let output = try await scan.extract(choice.id)
        XCTAssertEqual(output.width, item.width)
        XCTAssertEqual(output.height, item.height)
        XCTAssertLessThan(try pixel(output, x: 2, y: 2)[3], 32)
        #endif
    }
    #endif
}
