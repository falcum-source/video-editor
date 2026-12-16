import EditorCore
import Foundation
import XCTest
@testable import Editor

final class MediaImportBatchTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testUnfinishedBatchStaysOutOfCopiesAcrossRelaunchAndExplicitRestoreKeepsOwnSource() async throws {
        let files = FileManager.default
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let base = try store.create(name: "Game")
        let received = root.appendingPathComponent("Received.mov")
        let bytes = Data(repeating: 99, count: 2 << 20)
        try bytes.write(to: received)
        let media = store.mediaFolder(base.id)
        let unused = media.appendingPathComponent("ordinary.mov")
        try Data([1]).write(to: unused)
        var batch = try MediaImportBatch(root: store.root)
        defer { batch.cleanUp() }
        try await batch.add(received, index: 0)
        try await batch.add(received, index: 1)
        let first = batch.inputs[0], second = batch.inputs[1]
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertFalse(first.url.path.hasPrefix(store.root.path + "/"))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: media.path), ["ordinary.mov"])

        // Simulate termination after the first AV file reached its final URL.
        let receipt = try MediaImportReceipt(batch, in: store.importReceipts(base.id))
        let target = media.appendingPathComponent(first.url.lastPathComponent)
        _ = try await MediaImportStorage.install(first.url, at: target, moving: true, expected: first.revision)
        try store.rename(base.id, to: "Other window")
        XCTAssertFalse(receipt.retire(saved: try store.open(base.id), media: media))
        let fresh = ProjectStore(root: store.root)
        let copy = try fresh.duplicate(base.id)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: fresh.mediaFolder(copy.id).path), ["ordinary.mov"])
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        XCTAssertEqual(try Data(contentsOf: received), bytes)
        XCTAssertEqual(try Data(contentsOf: second.url), bytes)

        var snapshot = base
        let item = MediaItem(id: first.id, name: first.name, kind: .video, fileName: target.lastPathComponent,
                             duration: Time(seconds: 1))
        snapshot.media = [item]
        _ = try snapshot.insert(media: item.id, inTrack: XCTUnwrap(snapshot.videoTracks.first?.id), at: .zero)
        var queue = ExportQueue()
        queue.add(try ExportQueueItem(project: snapshot, settings: ExportSettings(), title: "Held"))
        fresh.exportSources.saved(queue, rendering: snapshot)
        let restored = try fresh.duplicate(base.id, restoring: snapshot)
        XCTAssertEqual(try Data(contentsOf: fresh.mediaFolder(restored.id).appendingPathComponent(item.fileName)), bytes)
        XCTAssertTrue(fresh.exportSources.protectsRecording(project: base.id, name: item.fileName))
        XCTAssertTrue(files.fileExists(atPath: receipt.url.path))
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        let another = try fresh.duplicate(base.id)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: fresh.mediaFolder(another.id).path), ["ordinary.mov"])
    }

    func testConcurrentReceiptsRetireIndependentlyAndChangedScratchIsRejected() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let base = try store.create(name: "Two editors")
        let file = root.appendingPathComponent("Mic.m4a")
        try Data([1]).write(to: file)
        let folder = store.importReceipts(base.id)
        let media = store.mediaFolder(base.id)
        var first = try MediaImportBatch(root: store.root)
        defer { first.cleanUp() }
        var second = try MediaImportBatch(root: store.root)
        defer { second.cleanUp() }
        try await first.add(file, index: 0)
        try await second.add(file, index: 0)
        try await second.add(file, index: 1)
        let a = try MediaImportReceipt(first, in: folder), b = try MediaImportReceipt(second, in: folder)
        let firstFile = first.inputs[0], secondFile = second.inputs[0], changed = second.inputs[1]
        for input in [firstFile, secondFile] {
            let target = media.appendingPathComponent(input.url.lastPathComponent)
            _ = try await MediaImportStorage.install(input.url, at: target, moving: true, expected: input.revision)
        }
        try Data([2]).write(to: changed.url, options: .atomic)
        let target = media.appendingPathComponent(changed.url.lastPathComponent)
        do {
            _ = try await MediaImportStorage.install(changed.url, at: target, moving: true, expected: changed.revision)
            XCTFail("Unexpectedly installed a changed file")
        } catch is MediaImportStorage.Changed {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        var saved = base
        saved.media = [MediaItem(id: firstFile.id, name: "A", kind: .audio, fileName: firstFile.url.lastPathComponent,
                                 duration: Time(seconds: 1), hasAudio: true)]
        try store.save(saved)
        XCTAssertTrue(a.retire(saved: saved, media: media))
        XCTAssertFalse(b.retire(saved: saved, media: media))
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.url.path))
        let copy = try store.duplicate(base.id)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.mediaFolder(copy.id).path),
                       [firstFile.url.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: media.appendingPathComponent(secondFile.url.lastPathComponent)), Data([1]))
        XCTAssertEqual(try Data(contentsOf: file), Data([1]))
    }

    func testUnreadableReceiptStopsDuplicationWithoutLockingOriginalProject() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let original = try store.create(name: "Recoverable")
        let media = store.mediaFolder(original.id)
        let source = root.appendingPathComponent("private.mov")
        try Data([42]).write(to: source)
        var batch = try MediaImportBatch(root: store.root)
        defer { batch.cleanUp() }
        try await batch.add(source, index: 0)
        let receipt = try MediaImportReceipt(batch, in: store.importReceipts(original.id))
        let item = try XCTUnwrap(batch.inputs.first)
        let target = media.appendingPathComponent(item.url.lastPathComponent)
        _ = try await MediaImportStorage.install(item.url, at: target, moving: true, expected: item.revision)
        let intact = try Data(contentsOf: receipt.url)
        try Data("truncated".utf8).write(to: receipt.url, options: .atomic)
        let fresh = ProjectStore(root: store.root)
        XCTAssertEqual(try fresh.open(original.id), original)
        XCTAssertThrowsError(try fresh.duplicate(original.id))
        try fresh.rename(original.id, to: "Intact")
        XCTAssertEqual(try fresh.open(original.id).name, "Intact")
        XCTAssertEqual(fresh.summaries.count, 1)
        XCTAssertEqual(try Data(contentsOf: target), Data([42]))

        try intact.write(to: receipt.url, options: .atomic)
        let copy = try fresh.duplicate(original.id)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fresh.mediaFolder(copy.id).path).isEmpty)
        XCTAssertEqual(try Data(contentsOf: target), Data([42]))
    }
}
