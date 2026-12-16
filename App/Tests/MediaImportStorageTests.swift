import Foundation
import XCTest
@testable import Editor

final class MediaImportStorageTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var media: URL { root.appendingPathComponent("Media") }
    private var source: URL { root.appendingPathComponent("Camera.mov") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: source)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    func testSiblingLinkCopiesItsRecordingAndCannotPointOutsideTheProvider() throws {
        let link = root.appendingPathComponent("Alias.mov")
        let target = media.appendingPathComponent("Copy.mov")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        try MediaImportStorage.copy(link, to: target)
        XCTAssertNotNil(MediaFileIdentity.readOnWorker(target))
        try FileManager.default.removeItem(at: source)
        XCTAssertEqual(try Data(contentsOf: target), Data([1, 2, 3]))

        let remote = media.appendingPathComponent("Other.mov")
        try FileManager.default.createSymbolicLink(at: remote, withDestinationURL: root.appendingPathComponent("Alias.mov"))
        let privateFile = root.appendingPathComponent("Private.mov")
        try Data([4]).write(to: privateFile)
        let outside = media.appendingPathComponent("Outside.mov")
        try FileManager.default.createSymbolicLink(at: outside, withDestinationURL: privateFile)
        XCTAssertThrowsError(try MediaImportStorage.copy(outside, to: source))
        XCTAssertThrowsError(try MediaImportStorage.copy(remote, to: source))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func testCopyRejectsPartialBytesAndSameSizeSourceReplacement() throws {
        let short = root.appendingPathComponent("Partial.mov")
        XCTAssertThrowsError(try MediaImportStorage.copy(source, to: short, clone: { _, target in
            (try? Data([1]).write(to: target)) != nil
        })) { XCTAssertTrue($0 is MediaImportStorage.Changed) }
        let changed = root.appendingPathComponent("Changed.mov")
        XCTAssertThrowsError(try MediaImportStorage.copy(source, to: changed, clone: { original, target in
            do {
                try Data(contentsOf: original).write(to: target)
                try Data([3, 2, 1]).write(to: original, options: .atomic)
                return true
            } catch { return false }
        })) { XCTAssertTrue($0 is MediaImportStorage.Changed) }
        let fallback = root.appendingPathComponent("Fallback.mov")
        try MediaImportStorage.copy(source, to: fallback, clone: { _, _ in false })
        XCTAssertEqual(try Data(contentsOf: fallback), Data([3, 2, 1]))
    }

    func testCancelledInstallAndDuplicateDestinationNeverReplaceTheOriginal() async throws {
        let target = media.appendingPathComponent("Chosen.mov")
        let file = source
        for moving in [true, false] {
            do {
                _ = try await Task {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return try await MediaImportStorage.install(file, at: target, moving: moving)
                }.value
                XCTFail("Cancelled install succeeded")
            } catch is CancellationError {}
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: media.path), [])
        try Data([42]).write(to: target)
        for moving in [true, false] {
            do {
                _ = try await MediaImportStorage.install(source, at: target, moving: moving)
                XCTFail("Overwrote a file that already existed")
            } catch {}
            XCTAssertEqual(try Data(contentsOf: source), Data([1, 2, 3]))
            XCTAssertEqual(try Data(contentsOf: target), Data([42]))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: media.path), ["Chosen.mov"])
        }
    }

    func testFallbackCopyCanStopBetweenChunksAndDirectoryIsNeverMedia() async throws {
        let target = media.appendingPathComponent("Copy.mov")
        let input = source
        try Data(repeating: 8, count: 4 << 20).write(to: input)
        XCTAssertThrowsError(try MediaImportStorage.copy(root, to: target))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        do {
            try await Task {
                try MediaImportStorage.copy(input, to: target, progress: { fraction in
                    XCTAssertEqual(fraction, 0.25)
                    withUnsafeCurrentTask { $0?.cancel() }
                }, clone: { _, _ in false })
            }.value
            XCTFail("Cancelled copy succeeded")
        } catch is CancellationError {}
        // The target here is private scratch, not a published Media item.
        XCTAssertEqual(MediaFileIdentity.readOnWorker(target)?.byteCount, 1 << 20)
        XCTAssertEqual(MediaFileIdentity.readOnWorker(input)?.byteCount, 4 << 20)
    }

    func testSecondSelectionReplacedWhileFirstCopiesRequiresReselection() async throws {
        let later = root.appendingPathComponent("Mic.mov")
        try Data([4, 5, 6]).write(to: later)
        let chosen = await MediaImportStorage.selections([source, later])
        let original = try XCTUnwrap(chosen[1])
        let attributes = try FileManager.default.attributesOfItem(atPath: later.path)
        try Data([7, 8, 9]).write(to: later, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: try XCTUnwrap(attributes[.modificationDate])],
                                              ofItemAtPath: later.path)
        let target = media.appendingPathComponent("Mic.mov")
        do {
            _ = try await MediaImportStorage.install(later, at: target, moving: false, expected: original)
            XCTFail("A different recording was imported")
        } catch is MediaImportStorage.Changed {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        let reviewed = MediaImportStorage.selectedRevision(later)
        _ = try await MediaImportStorage.install(later, at: target, moving: false, expected: reviewed)
        XCTAssertEqual(try Data(contentsOf: target), Data([7, 8, 9]))
    }
}
