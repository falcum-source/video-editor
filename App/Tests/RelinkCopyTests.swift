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
        let copyID = try await editor.restoreVersion(version, asCopy: true)
        XCTAssertNotEqual(copyID, project.id)
        XCTAssertEqual(editor.transcripts.transcript(item.id), second)
        XCTAssertEqual(editor.transcripts.confirmedMicrophones[item.id], [0])

        let disk = ProjectStore(root: store.root)
        let copy = try disk.open(copyID)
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
}
