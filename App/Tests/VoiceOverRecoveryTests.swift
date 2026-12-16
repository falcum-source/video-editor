import EditorCore
import XCTest
@testable import Editor

final class VoiceOverRecoveryTests: XCTestCase {
    private var project = Project(name: "Interview")
    private var root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var media: URL { root.appendingPathComponent("Media") }
    private var journal: VoiceOverRecovery { VoiceOverRecovery(project: project.id, media: media, storage: root) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func record(_ owner: VoiceOverRecovery) throws -> UUID {
        let id = UUID()
        try Data([1, 2, 3]).write(to: owner.recording(id))
        owner.began(id)
        return id
    }

    private func file(_ id: UUID) -> MediaItem {
        MediaItem(id: id, name: "Voice-over 1", kind: .audio, fileName: id.uuidString + ".m4a",
                  duration: Time(seconds: 1), hasAudio: true)
    }

    func testOnlyMarkedRecordingsAppearAfterCrashOrFailedProbe() throws {
        let next = journal
        try Data([0]).write(to: next.recording(UUID()))
        var owner: VoiceOverRecovery? = journal
        let interrupted = try record(try XCTUnwrap(owner))
        XCTAssertTrue(next.pending(in: project).isEmpty)
        let stream = try FileHandle(forWritingTo: next.recording(interrupted))
        try stream.seekToEnd()
        try stream.write(contentsOf: Data([4, 5, 6]))
        try stream.close()
        owner = nil
        XCTAssertEqual(next.pending(in: project).map(\.id), [interrupted])
        let failed = try record(next)
        next.stopped(failed)
        next.release(failed)
        let ids = Set(next.pending(in: project).map(\.id))
        XCTAssertEqual(ids, [interrupted, failed])
        XCTAssertTrue(next.pending(in: Project(name: "Other")).isEmpty)
    }

    func testCaptureCannotPlaceOrDeleteReplacementBeforeOrAfterStop() throws {
        let owner = journal
        for replaceBeforeStop in [true, false] {
            let id = try record(owner)
            XCTAssertNil(owner.sealedCapture(id, in: project))
            if !replaceBeforeStop {
                owner.stopped(id)
                XCTAssertNotNil(owner.sealedCapture(id, in: project))
            }
            let replacement = Data([7, 8, 9])
            try replacement.write(to: owner.recording(id), options: .atomic)
            owner.stopped(id)
            XCTAssertNil(owner.sealedCapture(id, in: project))
            XCTAssertThrowsError(try owner.discardCapture(id, in: project))
            XCTAssertEqual(try Data(contentsOf: owner.recording(id)), replacement)
        }
    }

    func testFailedReceiptWriteDoesNotPreventSafePlacementOrCancel() throws {
        let blocked = root.appendingPathComponent("not-a-folder")
        try Data([0]).write(to: blocked)
        let owner = VoiceOverRecovery(project: project.id, media: media, storage: blocked)
        let id = try record(owner)
        owner.stopped(id)
        XCTAssertNotNil(owner.sealedCapture(id, in: project))
        var referenced = project
        referenced.media = [file(id)]
        XCTAssertNil(owner.sealedCapture(id, in: referenced))
        try owner.discardCapture(id, in: project)
        XCTAssertFalse(FileManager.default.fileExists(atPath: owner.recording(id).path))
    }

    func testReceiptDirectoryCreationRetriesAtStopReleaseAndWindowClose() throws {
        for phase in ["stop", "release", "close"] {
            let storage = root.appendingPathComponent(phase)
            try Data([0]).write(to: storage)
            var owner: VoiceOverRecovery? = VoiceOverRecovery(project: project.id, media: media, storage: storage)
            let id = try record(try XCTUnwrap(owner))
            let other = VoiceOverRecovery(project: project.id, media: media, storage: storage)
            if phase != "stop" { owner?.stopped(id) }
            try FileManager.default.removeItem(at: storage)
            if phase == "stop" {
                owner?.stopped(id)
                let directory = storage.appendingPathComponent("VoiceOverRecovery/\(project.id.uuidString)")
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [id.uuidString + ".json"])
            }
            XCTAssertTrue(other.pending(in: project).isEmpty)
            if phase != "close" { XCTAssertEqual(owner?.release(id), true) }
            owner = nil
            let take = try XCTUnwrap(other.pending(in: project).first)
            XCTAssertEqual(take.id, id)
            XCTAssertEqual(take.receipt.closedFile, take.identity.renderToken)
            XCTAssertEqual(try other.privateRecordings(in: project), [file(id).fileName.lowercased()])
        }
    }

    func testRetryDoesNotAdoptChangedBytesOrRestoreCommittedOrUndoneReceipts() throws {
        let storage = root.appendingPathComponent("blocked")
        try Data([0]).write(to: storage)
        let owner = VoiceOverRecovery(project: project.id, media: media, storage: storage)
        let changed = try record(owner), committed = try record(owner), undone = try record(owner)
        for id in [changed, committed, undone] { owner.stopped(id) }
        try FileManager.default.removeItem(at: storage)
        let stream = try FileHandle(forWritingTo: owner.recording(changed))
        try stream.seekToEnd()
        try stream.write(contentsOf: Data([7]))
        try stream.close()
        XCTAssertFalse(owner.release(changed))
        var edited = project
        edited.media = [file(committed)]
        owner.committed(edited)
        edited.media = [file(undone)]
        owner.undo(from: edited, to: project)
        XCTAssertTrue(owner.pending(in: project).isEmpty)
        XCTAssertEqual(try Data(contentsOf: owner.recording(changed)), Data([1, 2, 3, 7]))
    }

    func testReceiptRetryCannotReplaceAnotherRecordingEntry() throws {
        let owner = journal
        let id = try record(owner)
        let marker = root.appendingPathComponent("VoiceOverRecovery/\(project.id.uuidString)/\(id.uuidString).json")
        let other = VoiceOverReceipt(project: project.id, id: id, date: Date(), fileID: "other")
        let bytes = try JSONEncoder().encode(other)
        try bytes.write(to: marker, options: .atomic)
        owner.stopped(id)
        XCTAssertFalse(owner.release(id))
        XCTAssertEqual(try Data(contentsOf: marker), bytes)
        XCTAssertTrue(owner.pending(in: project).isEmpty)
    }

    func testReservedTakeCannotForgetAReplacedReceipt() throws {
        let owner = journal
        let id = try record(owner)
        owner.stopped(id)
        owner.release(id)
        let take = try XCTUnwrap(owner.pending(in: project).first)
        XCTAssertTrue(owner.reserve(take, in: project))
        let marker = root.appendingPathComponent("VoiceOverRecovery/\(project.id.uuidString)/\(id.uuidString).json")
        let replacement = VoiceOverReceipt(project: project.id, id: id, date: Date(), fileID: "other")
        let bytes = try JSONEncoder().encode(replacement)
        try bytes.write(to: marker, options: .atomic)
        var edited = project
        edited.media = [file(id)]
        owner.committed(edited)
        XCTAssertEqual(try Data(contentsOf: marker), bytes)
    }

    func testDiscardProtectsUnsavedQueueSnapshotAndCancelledReaderUntilItUnwinds() throws {
        let owner = journal
        let id = try record(owner)
        owner.stopped(id)
        owner.release(id)
        let take = try XCTUnwrap(owner.pending(in: project).first)
        var edited = project
        edited.media = [file(id)]
        _ = try edited.insert(media: id, inTrack: edited.audioTracks[0].id, at: .zero)
        let item = try ExportQueueItem(project: edited, settings: ExportSettings(), title: "Take")
        var queue = ExportQueue()
        queue.add(item)
        let holds = ExportSourceHolds()
        holds.deferCleanup(queue: queue)
        XCTAssertThrowsError(try owner.discard(take, in: project, exports: holds))
        holds.saved(queue, rendering: nil)
        XCTAssertThrowsError(try owner.discard(take, in: project, exports: holds))
        XCTAssertTrue(holds.protectsRecording(project: project.id, name: take.receipt.name.lowercased()))
        XCTAssertFalse(holds.protectsRecording(project: UUID(), name: take.receipt.name))
        XCTAssertFalse(holds.protectsRecording(project: project.id, name: file(UUID()).fileName))
        queue.cancel(item.id)
        holds.deferCleanup(queue: queue)
        XCTAssertThrowsError(try owner.discard(take, in: project, exports: holds))
        holds.saved(queue, rendering: edited)
        XCTAssertThrowsError(try owner.discard(take, in: project, exports: holds))
        XCTAssertEqual(try Data(contentsOf: owner.recording(id)), Data([1, 2, 3]))
        holds.saved(queue, rendering: nil)
        try owner.discard(take, in: project, exports: holds)
        XCTAssertFalse(FileManager.default.fileExists(atPath: owner.recording(id).path))
    }

    func testDuplicateExclusionAndDiscardRespectCurrentAndVersionMedia() throws {
        let owner = journal
        let recording = try record(owner), failed = try record(owner)
        let saved = try record(owner), historical = try record(owner)
        for id in [failed, saved, historical] {
            owner.stopped(id)
            owner.release(id)
        }
        project.media = [file(saved)]
        let versions = root.appendingPathComponent(VersionIndex.folderName)
        try FileManager.default.createDirectory(at: versions, withIntermediateDirectories: true)
        var previous = project
        previous.media.append(file(historical))
        try ProjectFile.encode(previous).write(to: versions.appendingPathComponent(UUID().uuidString + ".json"))
        XCTAssertEqual(try journal.privateRecordings(in: project),
                       Set([recording, failed].map { file($0).fileName.lowercased() }))
        let old = try XCTUnwrap(journal.pending(in: project).first { $0.id == historical })
        XCTAssertThrowsError(try journal.discard(old, in: project, exports: ExportSourceHolds()))
        XCTAssertTrue(FileManager.default.fileExists(atPath: owner.recording(historical).path))
    }

    func testDiscardRejectsReplacementAndReferencedFilesEvenUnderDifferentMediaID() throws {
        let owner = journal
        let id = try record(owner)
        owner.stopped(id)
        owner.release(id)
        let take = try XCTUnwrap(owner.pending(in: project).first)
        var other = file(UUID())
        other.fileName = take.receipt.name
        var referenced = project
        referenced.media.append(other)
        XCTAssertThrowsError(try owner.discard(take, in: referenced, exports: ExportSourceHolds()))
        let replacement = Data([9, 9, 9])
        try replacement.write(to: owner.recording(id), options: .atomic)
        XCTAssertTrue(owner.pending(in: project).isEmpty)
        XCTAssertThrowsError(try owner.discard(take, in: project, exports: ExportSourceHolds()))
        XCTAssertEqual(try Data(contentsOf: owner.recording(id)), replacement)
    }

    func testReservationPreventsSecondWindowFromDiscardingOrRecoveringSameTake() throws {
        let a = journal, b = journal
        let id = try record(a)
        a.stopped(id)
        a.release(id)
        let take = try XCTUnwrap(a.pending(in: project).first)
        XCTAssertTrue(a.reserve(take, in: project))
        XCTAssertThrowsError(try b.discard(take, in: project, exports: ExportSourceHolds()))
        XCTAssertFalse(b.reserve(take, in: project))
        XCTAssertTrue(a.matches(take, in: project))
        a.release(id)
        try b.discard(take, in: project, exports: ExportSourceHolds())
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.recording(id).path))
        XCTAssertTrue(a.pending(in: project).isEmpty)
    }

    func testFailedSaveKeepsReceiptUntilMatchingCommitOrDeliberateUndo() throws {
        for undo in [true, false] {
            let other = journal
            var owner: VoiceOverRecovery? = journal
            let id = try record(try XCTUnwrap(owner))
            owner?.stopped(id)
            owner?.committed(project)
            XCTAssertTrue(other.pending(in: project).isEmpty)
            owner = nil
            let take = try XCTUnwrap(other.pending(in: project).first)
            XCTAssertTrue(other.reserve(take, in: project))
            var snapshot = project
            snapshot.media.append(file(id))
            if undo { other.undo(from: snapshot, to: project) }
            else { other.committed(snapshot) }
            XCTAssertTrue(journal.pending(in: project).isEmpty)
            XCTAssertTrue(FileManager.default.fileExists(atPath: other.recording(id).path))
        }
    }

    func testCrashAfterSaveRetiresReceiptButKeepsTheCommittedRecording() throws {
        let owner = journal
        let id = try record(owner)
        owner.stopped(id)
        owner.release(id)
        var saved = project
        saved.media.append(file(id))
        XCTAssertTrue(owner.pending(in: project, saved: saved).isEmpty)
        XCTAssertTrue(owner.pending(in: project).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: owner.recording(id).path))
    }

    func testStaleMarkerDoesNotFollowSymlinkToUnrelatedTake() throws {
        let owner = journal
        let id = try record(owner)
        owner.release(id)
        let url = owner.recording(id)
        let moved = owner.recording(UUID())
        try FileManager.default.moveItem(at: url, to: moved)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: moved)
        XCTAssertTrue(owner.pending(in: project).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.path))
    }
}
