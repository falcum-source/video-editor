import EditorCore
import Foundation
import XCTest
@testable import Editor

final class VersionFailureTests: XCTestCase {
    private func prepare(_ project: Project) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try ProjectFile.encode(project).write(to: root.appendingPathComponent("project.json"))
        return root
    }

    @MainActor
    func testFailedIndexWriteRollsBackBothWindowsAndCannotHideLaterSuccess() async throws {
        let project = Project(name: "Original")
        let folder = try prepare(project)
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = VersionKeeper(projectFolder: folder)
        let b = VersionKeeper(projectFolder: folder) { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        let first = try XCTUnwrap(a.take(project, kind: .manual, name: "Original"))
        a.flush()
        let failed = try XCTUnwrap(b.take(project, kind: .manual, name: "Failed"))
        b.flush()
        XCTAssertEqual(a.versions.map(\.id), [first.id])
        XCTAssertEqual(b.versions.map(\.id), [first.id])
        XCTAssertNotNil(a.writeWarning)
        XCTAssertNotNil(b.writeWarning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.folder.appendingPathComponent(failed.fileName).path))
        XCTAssertEqual(try b.project(of: first), project)
        XCTAssertTrue(b.rename(first.id, to: "Not saved"))
        b.flush()
        XCTAssertEqual(a.versions.first?.name, "Original")
        XCTAssertTrue(b.remove(first.id))
        b.flush()
        XCTAssertEqual(try a.project(of: first), project)
        let next = try XCTUnwrap(a.take(project, kind: .manual, name: "Newer"))
        a.flush()
        // Let the queued failure notifications arrive after a newer commit.
        await withCheckedContinuation { reply in DispatchQueue.main.async { reply.resume() } }
        for window in [a, b, VersionKeeper(projectFolder: folder)] {
            XCTAssertEqual(window.versions.map(\.id), [next.id, first.id])
            XCTAssertNil(window.writeWarning)
        }
    }

    @MainActor
    func testFirstFailureDoesNotBecomeAnOrphanOrRequireAnExplicitFlush() async throws {
        let project = Project(name: "Cut")
        let folder = try prepare(project)
        defer { try? FileManager.default.removeItem(at: folder) }
        let keeper = VersionKeeper(projectFolder: folder) { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        let peer = VersionKeeper(projectFolder: folder)
        XCTAssertNotNil(keeper.take(project, kind: .manual, name: "Failed"))
        let deadline = Date().addingTimeInterval(3)
        while peer.writeWarning == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(peer.writeWarning)
        XCTAssertTrue(keeper.versions.isEmpty)
        XCTAssertTrue(peer.versions.isEmpty)
        XCTAssertTrue(VersionKeeper.readIndex(keeper.folder).versions.isEmpty)
        let saved = try XCTUnwrap(peer.take(project, kind: .manual, name: "Retry"))
        XCTAssertEqual(try keeper.project(of: saved), project)
    }

    @MainActor
    func testFailedSafetyCopyBlocksRestoreAndRetryProtectsOldAutomaticTarget() async throws {
        let project = Project(name: "Cut")
        let folder = try prepare(project)
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = VersionKeeper(projectFolder: folder)
        let old = Date().addingTimeInterval(-VersionKeeper.maxAutomaticAge - 3600)
        let target = try XCTUnwrap(original.take(project, kind: .automatic, name: "Older", now: old))
        original.flush()
        let failing = VersionKeeper(projectFolder: folder) { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        var edit = project
        edit.name = "Pending edits"
        do {
            try await failing.saveBeforeRestoring(edit, target: target)
            XCTFail("Unwritten backup allowed restoration")
        } catch is VersionKeeper.BackupFailed {}
        XCTAssertEqual(try original.project(of: target), project)
        try await original.saveBeforeRestoring(edit, target: target)
        let reopened = VersionKeeper(projectFolder: folder)
        XCTAssertEqual(try reopened.project(of: target), project)
        let backup = try XCTUnwrap(reopened.versions.first)
        XCTAssertEqual(backup.kind, .beforeOperation)
        XCTAssertEqual(try reopened.project(of: backup), edit)
        // Deduplication alone cannot prove that the safety snapshot is readable.
        try Data([1]).write(to: reopened.folder.appendingPathComponent(backup.fileName))
        do {
            try await reopened.saveBeforeRestoring(edit, target: target)
            XCTFail("Changed backup allowed restoration")
        } catch is VersionKeeper.BackupFailed {}
    }

    @MainActor
    func testCancelledAndStaleRestoresNeverStartSafetyCopy() async throws {
        var project = Project(name: "Original")
        let folder = try prepare(project)
        defer { try? FileManager.default.removeItem(at: folder) }
        let keeper = VersionKeeper(projectFolder: folder)
        let target = try XCTUnwrap(keeper.take(project, kind: .manual, name: "First"))
        keeper.flush()
        project.name = "Edit"
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try await keeper.saveBeforeRestoring(project, target: target)
        }
        do {
            try await cancelled.value
            XCTFail("Cancelled backup was accepted")
        } catch is CancellationError {}
        let peer = VersionKeeper(projectFolder: folder)
        XCTAssertTrue(peer.rename(target.id, to: "Changed"))
        peer.flush()
        do {
            try await keeper.saveBeforeRestoring(project, target: target)
            XCTFail("Stale backup was accepted")
        } catch is VersionKeeper.Changed {}
        let disk = VersionKeeper(projectFolder: folder)
        XCTAssertEqual(disk.versions.map(\.name), ["Changed"])
    }

    @MainActor
    func testFinalSourceCheckCannotOutliveEitherVersionOrCancellation() async throws {
        enum Change { case backup, target, cancel }
        let original = Project(name: "Original")
        var edit = original
        edit.name = "Later edit"
        for change in [Change.backup, .target, .cancel] {
            let folder = try prepare(original)
            defer { try? FileManager.default.removeItem(at: folder) }
            let keeper = VersionKeeper(projectFolder: folder)
            defer { keeper.flush() }
            let target = try XCTUnwrap(keeper.take(original, kind: .manual, name: "Original"))
            keeper.flush()
            let operation = Task { @MainActor in
                try await keeper.saveBeforeRestoring(edit, target: target) {
                    let backup = try XCTUnwrap(keeper.versions.first { $0.kind == .beforeOperation })
                    switch change {
                    case .backup: XCTAssertTrue(keeper.remove(backup.id))
                    case .target: XCTAssertTrue(keeper.remove(target.id))
                    case .cancel: withUnsafeCurrentTask { $0?.cancel() }
                    }
                }
            }
            do {
                try await operation.value
                XCTFail("Accepted an invalid restore")
            } catch is VersionKeeper.BackupFailed { XCTAssertEqual(change, .backup) }
            catch is VersionKeeper.Changed { XCTAssertEqual(change, .target) }
            catch is CancellationError { XCTAssertEqual(change, .cancel) }
        }
    }

    @MainActor
    func testQueuedDeleteCannotPruneSnapshotAfterFailedRename() async throws {
        let project = Project(name: "Original")
        let folder = try prepare(project)
        defer { try? FileManager.default.removeItem(at: folder) }
        let editor = VersionKeeper(projectFolder: folder)
        let original = try XCTUnwrap(editor.take(project, kind: .manual, name: "First"))
        editor.flush()
        let gate = DispatchSemaphore(value: 0)
        let peer = VersionKeeper(projectFolder: folder) { _, _ in
            _ = gate.wait(timeout: .now() + 3)
            throw CocoaError(.fileWriteOutOfSpace)
        }
        XCTAssertTrue(peer.rename(original.id, to: "Pending"))
        XCTAssertTrue(editor.remove(original.id))
        gate.signal()
        editor.flush()
        XCTAssertNotNil(peer.writeWarning)
        XCTAssertEqual(try editor.project(of: original), project)
        let saved = try XCTUnwrap(editor.take(project, kind: .manual, name: "Later"))
        editor.flush()
        await withCheckedContinuation { reply in DispatchQueue.main.async { reply.resume() } }
        XCTAssertEqual(peer.versions.map(\.id), [saved.id, original.id])
        XCTAssertEqual(try VersionKeeper(projectFolder: folder).project(of: saved), project)
    }
}
