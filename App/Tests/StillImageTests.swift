import CoreImage
import EditorCore
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Editor

final class StillImageTests: XCTestCase {
    func testUprightJPEG() async throws { try await checkOrientation(.jpeg) }
    func testUprightHEIC() async throws { try await checkOrientation(.heic) }

    private func checkOrientation(_ type: UTType) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Source").appendingPathExtension(try XCTUnwrap(type.preferredFilenameExtension))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 640, height: 320, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 320))
        let image = try XCTUnwrap(ctx.makeImage())
        guard let writer = CGImageDestinationCreateWithURL(source as CFURL, type.identifier as CFString, 1, nil) else {
            throw XCTSkip("ImageIO encoder unavailable for \(type.identifier)")
        }
        CGImageDestinationAddImage(writer, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
        let written = CGImageDestinationFinalize(writer)
        if !written, type == .heic { throw XCTSkip("HEIC encoding unavailable on this simulator") }
        XCTAssertTrue(written)
        let library = MediaLibrary(folder: root.appendingPathComponent("Media"))
        let item = try await library.importFile(at: source)
        XCTAssertEqual(item.width, 320)
        XCTAssertEqual(item.height, 640)
        XCTAssertNil(item.animation)
        let url = library.url(item)
        let thumbnail = try XCTUnwrap(StillImage.decode(url, side: 480))
        XCTAssertEqual(thumbnail.width, 240, accuracy: 1)
        XCTAssertEqual(thumbnail.height, 480, accuracy: 1)
        let cache = StillCache()
        let preview = try XCTUnwrap(cache.frame(url, side: 320, ticket: StillTicket()))
        XCTAssertEqual(preview.bitmap.extent.size, CGSize(width: 160, height: 320))
        let final = try XCTUnwrap(cache.frame(url, side: 640, ticket: StillTicket()))
        XCTAssertEqual(final.bitmap.extent.size, CGSize(width: 320, height: 640))
        XCTAssertEqual(preview.revision, final.revision)

        // Simulate replacing the file in Files between playback and export.
        let data = NSMutableData()
        let updated = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(updated, image, [kCGImagePropertyOrientation: 1] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(updated))
        try (data as Data).write(to: url, options: .atomic)
        let replacement = try XCTUnwrap(cache.frame(url, side: 640, ticket: StillTicket()))
        XCTAssertEqual(replacement.bitmap.extent.size, CGSize(width: 640, height: 320))
        XCTAssertNotEqual(final.revision, replacement.revision)
        XCTAssertFalse(library.pictureRevisions.matches(url))
        await library.open([item])
        XCTAssertTrue(library.pictureRevisions.matches(url))
    }
}
