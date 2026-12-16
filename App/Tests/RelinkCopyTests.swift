import AVFoundation
import EditorCore
import XCTest
@testable import Editor

final class RelinkCopyTests: XCTestCase {
    private func interview(in folder: URL) async throws -> URL {
        let composition = AVMutableComposition()
        for frequency in [440.0, 660.0] {
            let url = folder.appendingPathComponent("Mic-\(frequency).m4a")
            try SampleMedia.makeTone(at: url, seconds: 1, frequency: frequency)
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            let source = try XCTUnwrap(tracks.first)
            let range = try await source.load(.timeRange)
            let target = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio,
                                                                    preferredTrackID: kCMPersistentTrackID_Invalid))
            try target.insertTimeRange(range, of: source, at: .zero)
        }
        let movie = folder.appendingPathComponent("Interview.mov")
        let session = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        session.outputURL = movie
        session.outputFileType = .mov
        await session.export()
        XCTAssertEqual(session.status, .completed, String(describing: session.error))
        return movie
    }

    @MainActor
    func testRestoreCopyAfterReopenKeepsEachRecordingsWordsAndConfirmedMic() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Interview")
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let source = try await interview(in: root)
        let item = try await library.importFile(at: source)
        XCTAssertEqual(item.audioStreamCount, 2)
        project.media.append(item)
        let track = try XCTUnwrap(project.audioTracks.first?.id)
        _ = try project.insert(media: item.id, inTrack: track, at: .zero, streams: .merged)
        try store.save(project)

        let word = TranscriptWord(text: "Guest", start: .zero, duration: Time(seconds: 0.4), speaker: 0)
        let first = Transcript(mediaID: item.id, locale: "en", words: [word], speakers: ["Kai"])
        var second = first
        second.words[0].text = "Replacement"
        second.words[0].speaker = nil
        second.words[0].speakerCleared = true
        second.speakers = ["Taylor"]
        let versionID: UUID
        let newFile: String
        do {
            let editor = EditorModel(project: project, store: store)
            defer {
                editor.close()
                editor.versionKeeper.flush()
                store.thumbnailer.cancel(project.id)
            }
            try editor.transcripts.saveDetected([item.id: first], streams: [item.id: [1]], chosen: [item.id])
            versionID = try XCTUnwrap(editor.saveVersion(name: "Guest mic")).id
            let replacement = root.appendingPathComponent("Replacement.m4a")
            try SampleMedia.makeTone(at: replacement, seconds: 2, frequency: 880)
            let notes = await editor.relink(mediaID: item.id, to: replacement, confirmChanges: { _ in true })
            XCTAssertNotNil(notes, editor.message ?? "Relink failed")
            let updated = try XCTUnwrap(editor.project.mediaItem(item.id))
            newFile = updated.fileName
            XCTAssertNotEqual(newFile, item.fileName)
            XCTAssertEqual(updated.audioStreamCount, 1)
            XCTAssertNil(editor.transcripts.transcript(item.id))
            try editor.transcripts.saveDetected([item.id: second], streams: [item.id: [0]], chosen: [item.id])
        }

        // A fresh editor has no undo stack to tell it which recording the version used.
        let reopened = ProjectStore(root: store.root)
        let editor = EditorModel(project: try reopened.open(project.id), store: reopened)
        defer {
            editor.close()
            editor.versionKeeper.flush()
            reopened.thumbnailer.cancel(project.id)
        }
        let version = try XCTUnwrap(editor.versions.first { $0.id == versionID })
        let thumbnail = reopened.thumbnailURL(project.id)
        try Data("new picture".utf8).write(to: thumbnail)
        let copyID = try await editor.restoreVersion(version, asCopy: true)
        XCTAssertNotEqual(copyID, project.id)
        XCTAssertEqual(editor.transcripts.transcript(item.id), second)
        XCTAssertEqual(editor.transcripts.confirmedMicrophones[item.id], [0])

        let disk = ProjectStore(root: store.root)
        let copy = try disk.open(copyID)
        XCTAssertNil(disk.summary(copyID)?.thumbnailURL)
        XCTAssertEqual(try Data(contentsOf: thumbnail), Data("new picture".utf8))
        XCTAssertTrue(VersionKeeper(projectFolder: disk.folder(copyID)).versions.isEmpty)
        let restored = TranscriptStore(folder: disk.folder(copyID).appendingPathComponent("Transcripts"))
        XCTAssertEqual(copy.mediaItem(item.id)?.fileName, item.fileName)
        XCTAssertEqual(restored.transcript(item.id), first)
        XCTAssertEqual(restored.confirmedMicrophones[item.id], [1])
        let clip = try XCTUnwrap(copy.audioTracks.first?.clips.first)
        XCTAssertEqual(copy.censorStreams(clip, sourceStreams: restored.confirmedMicrophones), [1])

        let current = try disk.open(project.id)
        let active = TranscriptStore(folder: disk.folder(project.id).appendingPathComponent("Transcripts"))
        XCTAssertEqual(current.mediaItem(item.id)?.fileName, newFile)
        XCTAssertEqual(active.transcript(item.id), second)
        XCTAssertEqual(active.confirmedMicrophones[item.id], [0])
    }

    @MainActor
    func testCopyReadsActualSavedSourceWithoutOverwritingAnotherWindow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var project = try store.create(name: "Interview")
        let item = MediaItem(name: "Host", kind: .audio, fileName: "a.m4a", duration: Time(seconds: 1))
        project.media = [item]
        try Data([0]).write(to: store.mediaFolder(project.id).appendingPathComponent(item.fileName))
        try store.save(project)
        let editor = EditorModel(project: project, store: store)
        let version = try XCTUnwrap(editor.saveVersion(name: "First"))
        editor.versionKeeper.flush()

        // A different window relinks the same media ID. The open editor still
        // shows A, but its copy must not apply recording B’s old-format words to A.
        project.media[0].fileName = "b.m4a"
        try Data([1]).write(to: store.mediaFolder(project.id).appendingPathComponent("b.m4a"))
        try store.save(project)
        let folder = store.folder(project.id).appendingPathComponent("Transcripts")
        let records = TranscriptStore(folder: folder)
        let newer = Transcript(mediaID: item.id, locale: "en", words: [], speakers: ["Replacement"])
        try records.saveDetected([item.id: newer], streams: [item.id: [0]], chosen: [item.id])
        let copyID = try await editor.restoreVersion(version, asCopy: true)
        let disk = ProjectStore(root: root)
        XCTAssertEqual(try disk.open(project.id), project)
        XCTAssertEqual(try disk.open(copyID).media, [item])
        let copy = TranscriptStore(folder: disk.folder(copyID).appendingPathComponent("Transcripts"))
        XCTAssertNil(copy.transcript(item.id))
        XCTAssertNil(copy.confirmedMicrophones[item.id])
        XCTAssertEqual(TranscriptStore(folder: folder).transcript(item.id), newer)
    }

    @MainActor
    func testCopyDoesNotFlushOrDiscardPendingTimelineChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        let project = try store.create(name: "Interview")
        let editor = EditorModel(project: project, store: store)
        let version = try XCTUnwrap(editor.saveVersion(name: "First"))
        XCTAssertTrue(editor.edit("Add audio track") { _ = $0.addTrack(.audio) })
        let pending = editor.rootProject
        XCTAssertNotEqual(pending.tracks, project.tracks)
        let copyID = try await editor.restoreVersion(version, asCopy: true)
        XCTAssertEqual(editor.rootProject, pending)
        let disk = ProjectStore(root: root)
        XCTAssertEqual(try disk.open(project.id), project)
        XCTAssertEqual(try disk.open(copyID).tracks, project.tracks)
        editor.close()
        editor.versionKeeper.flush()
        store.thumbnailer.cancel(project.id)
        XCTAssertEqual(try disk.open(project.id), pending)
    }

    @MainActor
    func testUnreadableBackupLeavesNoPartialCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var project = try store.create(name: "Interview")
        let item = MediaItem(name: "Host", kind: .audio, fileName: "a.m4a", duration: Time(seconds: 1))
        project.media = [item]
        try Data([0]).write(to: store.mediaFolder(project.id).appendingPathComponent(item.fileName))
        try store.save(project)
        let folder = store.folder(project.id)
        let keeper = VersionKeeper(projectFolder: folder)
        let version = try XCTUnwrap(keeper.take(project, kind: .manual, name: "First"))
        keeper.flush()
        let records = TranscriptStore(folder: folder.appendingPathComponent("Transcripts"), media: [item])
        let old = Transcript(mediaID: item.id, locale: "en", words: [], speakers: ["Host"])
        try records.saveDetected([item.id: old], streams: [item.id: [0]], chosen: [item.id])
        project.media[0].fileName = "b.m4a"
        try records.archiveForRelink(item.id, from: item.fileName, restoring: project.media[0].fileName)
        try store.save(project)
        let backups = folder.appendingPathComponent("Previous Transcripts")
        let backup = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil).first)
        try Data("invalid".utf8).write(to: backup)
        let editor = EditorModel(project: project, store: store)
        do {
            _ = try await editor.restoreVersion(version, asCopy: true)
            XCTFail("Should reject an unreadable saved transcript")
        } catch is DecodingError {}
        XCTAssertEqual(store.summaries.map(\.id), [project.id])
        XCTAssertEqual(store.projects.map(\.id), [project.id])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [project.id.uuidString])
        XCTAssertEqual(try ProjectStore(root: root).open(project.id), project)
    }

    @MainActor
    func testMissingVersionUsesOnlyItsOwnOptimizedRecordingAfterReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var project = try store.create(name: "Interview")
        var item = MediaItem(name: "Guest", kind: .video, fileName: "first.mov", duration: Time(seconds: 2),
                             width: 640, height: 360, frameRate: .fps30, hasAudio: true)
        item.audioStreams = [MediaAudioStream(index: 0, trackID: 12), MediaAudioStream(index: 1, trackID: 14)]
        project.media = [item]
        let track = try XCTUnwrap(project.videoTracks.first?.id)
        _ = try project.insert(media: item.id, inTrack: track, at: .zero, streams: .merged)
        try store.save(project)
        let folder = store.folder(project.id)
        let keeper = VersionKeeper(projectFolder: folder)
        let version = try XCTUnwrap(keeper.take(project, kind: .manual, name: "Before optimisation"))
        keeper.flush()
        let words = [TranscriptWord(text: "Hello", start: .zero, duration: Time(seconds: 0.5), speaker: 0)]
        let interview = Transcript(mediaID: item.id, locale: "en", words: words, speakers: ["Guest"])
        let records = TranscriptStore(folder: folder.appendingPathComponent("Transcripts"), media: [item])
        try records.saveDetected([item.id: interview], streams: [item.id: [1]], chosen: [item.id])
        try records.useOptimizedCopy(item.id, from: item.fileName, to: "optimized.mov")
        project.media[0].fileName = "optimized.mov"
        project.media[0].audioStreams = [MediaAudioStream(index: 0, trackID: 2), MediaAudioStream(index: 1, trackID: 3)]
        project.media[0].frameRate = .fps60
        // Model the folder after cleanup. These storage-only fixtures are never decoded.
        try Data([1]).write(to: store.mediaFolder(project.id).appendingPathComponent("optimized.mov"))
        try store.save(project)

        let reopened = ProjectStore(root: root)
        let editor = EditorModel(project: try reopened.open(project.id), store: reopened)
        let copyID = try await editor.restoreVersion(version, asCopy: true)
        let disk = ProjectStore(root: root)
        let copy = try disk.open(copyID)
        let restored = EditorModel(project: copy, store: disk)
        XCTAssertEqual(copy.media, project.media)
        XCTAssertEqual(restored.transcripts.transcript(item.id), interview)
        XCTAssertEqual(restored.transcripts.confirmedMicrophones[item.id], [1])
        XCTAssertEqual(try disk.open(project.id), project)

        // Matching UUID, stream count, timing and dimensions alone never authorize a relink.
        try records.archiveForRelink(item.id, from: "optimized.mov", restoring: "unrelated.mov")
        project.media[0].fileName = "unrelated.mov"
        try Data([2]).write(to: store.mediaFolder(project.id).appendingPathComponent("unrelated.mov"))
        try store.save(project)
        let unrelated = EditorModel(project: project, store: store)
        let offlineID = try await unrelated.restoreVersion(version, asCopy: true)
        let offline = try store.open(offlineID)
        XCTAssertEqual(offline.mediaItem(item.id)?.fileName, "")
        XCTAssertTrue(EditorModel(project: offline, store: store).transcripts.confirmedMicrophones.isEmpty)
    }
}
