import EditorCore
import XCTest
@testable import Editor

final class MediaDerivativeKeyTests: XCTestCase {
    func testSameLengthReplacementMissesPictureAndEveryReverseStream() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Media")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let item = MediaItem(name: "Take", kind: .video, fileName: "game.mov", duration: Time(seconds: 3), hasAudio: true)
        let url = folder.appendingPathComponent(item.fileName)
        let legacy = ProxyCacheKey.fileName(mediaID: item.id, fileName: item.fileName, byteCount: 256)
        var paths = Set<URL>()
        for byte in [UInt8(1), 2] {
            let content = Data(repeating: byte, count: 256)
            try content.write(to: url, options: .atomic)
            let revision = try XCTUnwrap(MediaFileIdentity.readOnWorker(url))
            let proxy = MediaDerivativeKey.proxy(item, revision: revision)
            XCTAssertNotEqual(proxy, legacy)
            XCTAssertTrue(ProxyCacheKey.belongs(proxy, to: item.id))
            XCTAssertNotEqual(proxy, MediaDerivativeKey.proxy(item, revision: revision, hdr: true))
            let reread = try XCTUnwrap(MediaFileIdentity.readOnWorker(url))
            XCTAssertEqual(proxy, MediaDerivativeKey.proxy(item, revision: reread))
            let reversed = MediaDerivativeKey.reversed(item, revision: revision, mediaFolder: folder)
            XCTAssertTrue(reversed.video.lastPathComponent.hasSuffix("-reversed-v3.mov"))
            XCTAssertTrue(reversed.audio.lastPathComponent.hasSuffix("-reversed.caf"))
            try FileManager.default.createDirectory(at: reversed.video.deletingLastPathComponent(), withIntermediateDirectories: true)
            let game = ReversedMedia.audioURL(reversed.audio, stream: 0, sourceTrackID: 2)
            let mic = ReversedMedia.audioURL(reversed.audio, stream: 1, sourceTrackID: 3)
            for path in [reversed.video, game, mic] {
                XCTAssertTrue(paths.insert(path).inserted)
                try await ReverseCacheWriter.shared.prepare(path) { try content.write(to: $0) }
                try await ReverseCacheWriter.shared.prepare(path) { _ in XCTFail("Warm cache missed") }
                XCTAssertEqual(try Data(contentsOf: path), content)
            }
            XCTAssertTrue(paths.insert(folder.appendingPathComponent(proxy)).inserted)
            var trimmed = item
            trimmed.duration = Time(seconds: 2.9)
            let other = MediaDerivativeKey.reversed(trimmed, revision: revision, mediaFolder: folder)
            XCTAssertNotEqual(reversed.video, other.video)
            XCTAssertNotEqual(reversed.audio, other.audio)
        }
    }
}
