import EditorCore
import Foundation
import XCTest
@testable import Editor

final class ConflictDraftTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    @MainActor
    func testColdStartRecoversLatestNestedSplitAndOnlyUnchangedMedia() async throws {
        let store = ProjectStore(root: root)
        let base = try store.create(name: "Other window")
        let media = store.mediaFolder(base.id)
        let known = MediaItem(name: "Take", kind: .audio, fileName: "take.wav", duration: Time(seconds: 3))
        let alias = MediaItem(name: "Alias", kind: .audio, fileName: known.fileName, duration: known.duration)
        let changed = MediaItem(name: "Changed", kind: .image, fileName: "still.png", duration: .zero)
        let unloaded = MediaItem(name: "Missing", kind: .image, fileName: "unknown.png", duration: .zero)
        for name in [known.fileName, changed.fileName, unloaded.fileName] {
            try Data([1, 2]).write(to: media.appendingPathComponent(name))
        }
        var local = base
        local.media = [known, alias, changed, unloaded]
        let sequence = try local.newSequence(name: "Narration")
        var nested = try XCTUnwrap(local.focused(on: sequence))
        let clip = Clip(mediaID: known.id, start: .zero, duration: known.duration)
        nested.tracks = [Track(kind: .audio, name: "Voice", clips: [clip])]
        _ = try nested.split(clip.id, at: Time(seconds: 1))
        local.absorb(nested)
        let owner = ConflictDrafts.Owner()
        func backup() throws {
            try store.conflicts.keep(local, for: owner) {
                $0.id == unloaded.id ? nil : MediaFileIdentity.readOnWorker(media.appendingPathComponent($0.fileName))
            }
        }
        try backup()
        local.name = "Latest timeline"
        try backup()
        try backup()
        store.conflicts.refresh()
        XCTAssertTrue(store.conflicts.available.isEmpty)
        try Data([3, 4]).write(to: media.appendingPathComponent(changed.fileName), options: .atomic)

        // A new store sees only durable state, before opening the source editor.
        let fresh = ProjectStore(root: root)
        var swept = false
        fresh.exportSources.sweep(project: base.id, editor: UUID()) { _ in swept = true }
        XCTAssertFalse(swept)
        fresh.conflicts.refresh()
        XCTAssertEqual(fresh.conflicts.available.count, 1)
        let entry = try XCTUnwrap(fresh.conflicts.available.first)
        let id = try await fresh.conflicts.recover(entry, in: fresh)
        XCTAssertNotEqual(id, base.id)
        let restored = try fresh.open(id)
        XCTAssertEqual(restored.name, "Latest timeline (recovered)")
        XCTAssertEqual(restored.nestedSequence(sequence)?.tracks.first?.clips.count, 2)
        XCTAssertEqual(restored.mediaItem(alias.id)?.fileName, known.fileName)
        XCTAssertEqual(restored.mediaItem(changed.id)?.fileName, "")
        XCTAssertEqual(restored.mediaItem(unloaded.id)?.fileName, "")
        let copied = fresh.mediaFolder(id)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: copied.path), [known.fileName])
        XCTAssertEqual(try Data(contentsOf: copied.appendingPathComponent(known.fileName)), Data([1, 2]))
        XCTAssertEqual(try fresh.open(base.id), base)
        XCTAssertFalse(fresh.conflicts.protects(base.id))
        fresh.exportSources.sweep(project: base.id, editor: UUID()) { _ in swept = true }
        XCTAssertTrue(swept)
        fresh.conflicts.refresh()
        XCTAssertTrue(fresh.conflicts.available.isEmpty)
    }

    @MainActor
    func testDeletedSourceRecoversOfflineAndRepeatedRecoveryIsSafe() async throws {
        let store = ProjectStore(root: root)
        var local = try store.create(name: "Deleted in Files")
        let item = MediaItem(name: "Lost", kind: .audio, fileName: "recording.m4a", duration: Time(seconds: 1))
        local.media = [item]
        let source = store.mediaFolder(local.id).appendingPathComponent(item.fileName)
        try Data([2]).write(to: source)
        let owner = ConflictDrafts.Owner()
        try store.conflicts.keep(local, for: owner) { _ in MediaFileIdentity.readOnWorker(source) }
        try FileManager.default.removeItem(at: store.folder(local.id))
        let fresh = ProjectStore(root: root)
        fresh.conflicts.refresh()
        let entry = try XCTUnwrap(fresh.conflicts.available.first)
        let id = try await fresh.conflicts.recover(entry, in: fresh)
        XCTAssertEqual(try fresh.open(id).mediaItem(item.id)?.fileName, "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.folder(local.id).path))
        do { _ = try await fresh.conflicts.recover(entry, in: fresh); XCTFail("Recovered twice") }
        catch ProjectStore.Failure.changed {}
        XCTAssertEqual(fresh.summaries.count, 1)
    }

    @MainActor
    func testFullDiskLeavesPreviousDraftAndStaleDiscardCannotDeleteNewerDraft() throws {
        let store = ProjectStore(root: root)
        var project = try store.create(name: "First")
        let folder = root.appendingPathComponent("Private")
        var full = false
        let drafts = ConflictDrafts(root: folder) { data, url, revision in
            if full { throw CocoaError(.fileWriteOutOfSpace) }
            return try ProjectWrite.publish(data, to: url, replacing: revision)
        }
        let owner = ConflictDrafts.Owner()
        try drafts.keep(project, for: owner) { _ in nil }
        let relaunched = ConflictDrafts(root: folder)
        relaunched.refresh()
        let first = try XCTUnwrap(relaunched.available.first)
        full = true
        project.name = "Second"
        XCTAssertThrowsError(try drafts.keep(project, for: owner) { _ in nil })
        relaunched.refresh()
        XCTAssertEqual(relaunched.available, [first])
        full = false
        try drafts.keep(project, for: owner) { _ in nil }
        XCTAssertThrowsError(try relaunched.discard(first))
        relaunched.refresh()
        let second = try XCTUnwrap(relaunched.available.first)
        XCTAssertEqual(second.name, "Second")
        try relaunched.discard(second)
        XCTAssertFalse(relaunched.protects(project.id))
        XCTAssertEqual(try store.open(project.id).name, "First")
    }

    @MainActor
    func testProtectedMediaDoesNotConsumeDraftOrPublishOfflineCopy() async throws {
        let store = ProjectStore(root: root)
        var local = try store.create(name: "Pending")
        let item = MediaItem(name: "Only take", kind: .audio, fileName: "original.m4a", duration: Time(seconds: 2))
        local.media = [item]
        let media = store.mediaFolder(local.id)
        let source = media.appendingPathComponent(item.fileName)
        try Data([1, 2, 3]).write(to: source)
        let owner = ConflictDrafts.Owner()
        try store.conflicts.keep(local, for: owner) { _ in MediaFileIdentity.readOnWorker(source) }
        let fresh = ProjectStore(root: root)
        fresh.conflicts.refresh()
        let entry = try XCTUnwrap(fresh.conflicts.available.first)
        let files = FileManager.default
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: media.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: media.path) }
        try XCTSkipIf(MediaFileIdentity.readOnWorker(source) != nil, "This filesystem ignores directory permissions")
        do {
            _ = try await fresh.conflicts.recover(entry, in: fresh)
            XCTFail("Temporary read failure must keep the original media link and draft")
        } catch {}
        XCTAssertFalse(files.fileExists(atPath: fresh.folder(entry.id).path))
        XCTAssertTrue(fresh.conflicts.protects(local.id))
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: media.path)
        let copy = try await fresh.conflicts.recover(entry, in: fresh)
        XCTAssertEqual(try fresh.open(copy).mediaItem(item.id)?.fileName, item.fileName)
        XCTAssertEqual(try Data(contentsOf: fresh.mediaFolder(copy).appendingPathComponent(item.fileName)), Data([1, 2, 3]))
        XCTAssertEqual(try fresh.open(local.id).media, [])
    }

    @MainActor
    func testProtectedDraftIsNeverPresentedAsDamagedOrDiscardedByStaleAction() async throws {
        let store = ProjectStore(root: root)
        let project = try store.create(name: "Saved")
        let draftRoot = root.appendingPathComponent("Private")
        let writer = ConflictDrafts(root: draftRoot)
        let owner = ConflictDrafts.Owner()
        try writer.keep(project, for: owner) { _ in nil }
        let reader = ConflictDrafts(root: draftRoot)
        reader.refresh()
        let path = draftRoot.appendingPathComponent(project.id.uuidString).appendingPathComponent(owner.id.uuidString + ".json")
        let files = FileManager.default
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: path.path)
        defer { try? files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path) }
        try XCTSkipIf(files.isReadableFile(atPath: path.path), "This filesystem ignores file permissions")
        reader.refresh()
        XCTAssertTrue(reader.available.isEmpty)
        XCTAssertTrue(reader.protects(project.id))

        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        reader.refresh()
        let restored = try XCTUnwrap(reader.available.first)
        XCTAssertEqual(restored.name, project.name)
        try Data("broken".utf8).write(to: path, options: .atomic)
        XCTAssertThrowsError(try reader.discard(restored))
        reader.refresh()
        let damaged = try XCTUnwrap(reader.available.first)
        XCTAssertNil(damaged.name)
        try reader.discard(damaged)
        XCTAssertFalse(reader.protects(project.id))
        XCTAssertEqual(try store.open(project.id), project)
    }
}
