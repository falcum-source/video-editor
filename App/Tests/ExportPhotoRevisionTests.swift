import CoreImage
import EditorCore
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Editor

final class ExportPhotoRevisionTests: XCTestCase {
    func testQueueUsesEachEditorsOwnPictureRevisionAcrossRelaunch() async throws {
        for moving in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let original = root.appendingPathComponent("Original/Media")
            let copy = root.appendingPathComponent("Copied/Media")
            for folder in [original, copy] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            var project = Project(name: "Interview")
            var item = MediaItem(name: "Overlay", kind: .image, fileName: moving ? "Café.gif" : "Café.png",
                                 duration: .zero, width: 40, height: 32)
            if moving { item.animation = StillAnimation(frameDurations: [.init(seconds: 0.1), .init(seconds: 0.2)]) }
            project.media = [item]
            try project.append(media: item.id, toTrack: project.videoTracks[0].id)
            let source = original.appendingPathComponent(item.fileName)
            let duplicate = copy.appendingPathComponent(item.fileName)
            func bind(_ library: MediaLibrary) throws -> ExportQueueFiles {
                try ExportQueueFiles(project: project, settings: .init(), folder: library.folder) { source in
                    library.photoRevision(source.fileName)
                }
            }
            let offline = MediaLibrary(folder: original)
            await offline.open(project.media)
            try Data("old".utf8).write(to: source)
            XCTAssertThrowsError(try bind(offline))
            try FileManager.default.copyItem(at: source, to: duplicate)
            let first = MediaLibrary(folder: original), copied = MediaLibrary(folder: copy)
            await first.open(project.media)
            await copied.open(project.media)
            let saved = try JSONEncoder().encode(bind(first))
            let before = try JSONDecoder().decode(ExportQueueFiles.self, from: saved)
            XCTAssertNil(before.problem(in: original))
            let independent = try bind(copied)
            let settings = RenderCacheSettings(width: 640, height: 360, salt: "pictures")
            let oldHash = try XCTUnwrap(first.pictureRevisions.units(project, settings: settings).first?.hash)
            try Data("new".utf8).write(to: source, options: .atomic)
            XCTAssertThrowsError(try bind(first))
            XCTAssertNotNil(before.problem(in: original))
            XCTAssertNil(independent.problem(in: copy))
            let reopened = MediaLibrary(folder: original)
            await reopened.open(project.media)
            XCTAssertNil(try bind(reopened).problem(in: original))
            XCTAssertThrowsError(try bind(first))
            XCTAssertNotEqual(oldHash, reopened.pictureRevisions.units(project, settings: settings).first?.hash)
        }
    }

    func testNewCompositionDiscardsBothAnimationFramesAndImageSource() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gif")
        defer { try? FileManager.default.removeItem(at: file) }
        func replace(width: Int) throws {
            let bytes = NSMutableData()
            let output = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, UTType.gif.identifier as CFString, 2, nil))
            let context = try XCTUnwrap(CGContext(data: nil, width: width, height: 32, bitsPerComponent: 8,
                                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            for red: CGFloat in [0, 1] {
                context.setFillColor(red: red, green: 0, blue: 0, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: 32))
                CGImageDestinationAddImage(output, try XCTUnwrap(context.makeImage()), nil)
            }
            XCTAssertTrue(CGImageDestinationFinalize(output))
            try (bytes as Data).write(to: file, options: .atomic)
        }
        let cache = AnimatedFrameCache()
        try replace(width: 40)
        XCTAssertEqual(cache.image(file, frame: 0, maxSide: 256)?.extent.width, 40)
        try replace(width: 80)
        let reopened = StillTicket()
        for index in [0, 1] {
            XCTAssertEqual(cache.image(file, frame: index, maxSide: 256, ticket: reopened)?.extent.width, 80)
        }
    }
}
