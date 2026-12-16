import AVFoundation
import EditorCore
import XCTest
@testable import Editor

final class MediaImportStagingTests: XCTestCase {
    func testTracksStayPrivateUntilCommitAndAreReusedOnOpen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("Sound.m4a")
        try SampleMedia.makeTone(at: file, seconds: 1)
        let library = MediaLibrary(folder: root.appendingPathComponent("Media"))
        let staged = try await library.stageImport(at: file)
        let playback = try XCTUnwrap(staged.playback)
        XCTAssertTrue(playback.canPlay(staged.item))
        XCTAssertNil(library.entry(staged.item.id))
        var extra = staged.item
        extra.audioStreams = [MediaAudioStream(index: 0), MediaAudioStream(index: 1)]
        XCTAssertFalse(playback.canPlay(extra))
        library.install(playback, for: staged.item.id)
        await library.open([staged.item])
        XCTAssertTrue(library.entry(staged.item.id)?.asset === playback.asset)
    }

    func testFailedOpenDoesNotPreventRetryAtSameURL() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = MediaLibrary(folder: root)
        let item = MediaItem(name: "Sound", kind: .audio, fileName: "Sound.m4a",
                             duration: Time(seconds: 1), hasAudio: true)
        await library.open([item])
        XCTAssertNil(library.entry(item.id))
        try SampleMedia.makeTone(at: library.url(item), seconds: 1)
        await library.open([item])
        XCTAssertNotNil(library.entry(item.id)?.audio)
    }

    func testDiscardingUnpublishedBatchLeavesAReplacementAlone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("Sound.m4a")
        try SampleMedia.makeTone(at: file, seconds: 1)
        let library = MediaLibrary(folder: root.appendingPathComponent("Media"))
        let a = try await library.stageImport(at: file)
        let b = try await library.stageImport(at: file)
        XCTAssertNotEqual(a.item.fileName, b.item.fileName)
        let replaced = library.url(b.item)
        try Data([42]).write(to: replaced, options: .atomic)
        library.discard(a)
        library.discard(b)
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.url(a.item).path))
        XCTAssertEqual(try Data(contentsOf: replaced), Data([42]))
        XCTAssertNil(library.entry(a.item.id))
        XCTAssertNil(library.entry(b.item.id))
    }
}
