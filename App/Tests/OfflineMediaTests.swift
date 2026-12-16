import AVFoundation
import EditorCore
import XCTest
@testable import Editor

final class OfflineMediaTests: XCTestCase {
    @MainActor
    func testMovedCopiesDuplicatesAndResume() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        let project = try await SampleMedia.makeDemoProject(in: store)
        let model = EditorModel(project: project, store: store)
        let item = try XCTUnwrap(project.media.first { $0.name == "Red" })
        let source = store.mediaFolder(project.id).appendingPathComponent(item.fileName)
        let moved = root.appendingPathComponent("Moved")
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        let original = moved.appendingPathComponent("RED.mp4")
        try FileManager.default.moveItem(at: source, to: original)
        let missing = await model.missingMediaFiles()
        XCTAssertEqual(missing.map(\.id), [item.id])
        XCTAssertEqual(model.rootProject, project)
        let duplicate = moved.appendingPathComponent("B")
        try FileManager.default.createDirectory(at: duplicate, withIntermediateDirectories: true)
        let other = duplicate.appendingPathComponent("red.mp4")
        try FileManager.default.copyItem(at: original, to: other)
        let notes = try await model.relinkMatchingFiles(in: moved, names: [item.id: item.name])
        XCTAssertEqual(notes, ["Ambiguous match for Red. Use Locate to choose the right file."])
        let unresolved = await model.missingMediaFiles()
        XCTAssertEqual(unresolved.map(\.id), [item.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(FileManager.default.contentsEqual(atPath: original.path, andPath: other.path))
        XCTAssertEqual(model.rootProject, project)
        try FileManager.default.moveItem(at: original, to: moved.appendingPathComponent(item.fileName))
        _ = try await model.relinkMatchingFiles(in: moved, names: [item.id: item.name])
        let remaining = await model.missingMediaFiles()
        XCTAssertTrue(remaining.isEmpty)
        model.close()
        let saved = try store.open(project.id)
        XCTAssertNotEqual(saved.mediaItem(item.id)?.fileName, item.fileName)
        XCTAssertEqual(saved.tracks, project.tracks)
        XCTAssertTrue(saved.problems().isEmpty)
    }

    @MainActor
    func testShorterNestedSourceNeedsApproval() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try await SampleMedia.makeDemoProject(in: store)
        let clip = try XCTUnwrap(project.videoTracks.first?.clips.first)
        let item = try XCTUnwrap(project.mediaItem(clip.mediaID))
        _ = try project.nest(clipIDs: [clip.id], name: "Interview")
        try store.save(project)
        try FileManager.default.removeItem(at: store.mediaFolder(project.id).appendingPathComponent(item.fileName))
        let replacement = root.appendingPathComponent("Short.mp4")
        try await SampleMedia.makeVideo(at: replacement, width: 320, height: 180, seconds: 1, color: SampleMedia.demoRed)
        let model = EditorModel(project: project, store: store)
        let folder = model.analysisFolder
        try HighlightLibrary.shared.save(.init(mediaID: item.id, duration: item.duration), in: folder)
        let scenes = SceneSignal(mediaID: item.id, range: clip.range, flashWindow: .zero,
                                 times: [], difference: [], flash: [])
        try SceneLibrary.shared.save(scenes, in: folder)
        let transcript = Transcript(mediaID: item.id, locale: "en", words: [], speakers: ["Alice"])
        try model.transcripts.save(transcript)
        let refused = await model.relink(mediaID: item.id, to: replacement) { changes in
            XCTAssertTrue(changes.contains { $0.contains("Interview") })
            return false
        }
        XCTAssertNil(refused)
        XCTAssertEqual(model.rootProject, project)
        XCTAssertEqual(model.transcripts.transcript(item.id), transcript)
        XCTAssertNotNil(HighlightLibrary.shared.signals(for: item.id, in: folder))
        XCTAssertEqual(SceneLibrary.shared.signal(for: item.id, in: folder), scenes)
        let changes = await model.relink(mediaID: item.id, to: replacement) { _ in true }
        XCTAssertFalse(try XCTUnwrap(changes).isEmpty)
        XCTAssertNil(HighlightLibrary.shared.signals(for: item.id, in: folder))
        XCTAssertNil(SceneLibrary.shared.signal(for: item.id, in: folder))
        XCTAssertNil(model.transcripts.transcript(item.id))
        XCTAssertNil(TranscriptStore(folder: model.transcripts.folder).transcript(item.id))
        let backups = store.folder(project.id).appendingPathComponent("Previous Transcripts")
        let backup = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil).first)
        XCTAssertEqual(Transcript.decode(try Data(contentsOf: backup)), transcript)
        XCTAssertTrue(model.rootProject.problems().isEmpty)
        XCTAssertLessThan(try XCTUnwrap(model.rootProject.nested.first?.duration), clip.duration)
        model.undo()
        XCTAssertEqual(model.rootProject, project)
        XCTAssertEqual(model.transcripts.transcript(item.id), transcript)
        model.redo()
        XCTAssertNil(model.transcripts.transcript(item.id))
        model.close()
    }

    @MainActor
    func testFailedAudioRelinkKeepsTracksAndUndoRestoresOriginalImmediately() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Audio", settings: .init(width: 1280, height: 720, frameRate: .fps30))
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let source = root.appendingPathComponent("Original.m4a")
        let replacement = root.appendingPathComponent("Replacement.m4a")
        try SampleMedia.makeTone(at: source, seconds: 1)
        try SampleMedia.makeTone(at: replacement, seconds: 2, frequency: 880)
        let item = try await library.importFile(at: source)
        project.media.append(item)
        let track = try XCTUnwrap(project.audioTracks.first?.id)
        _ = try project.insert(media: item.id, inTrack: track, at: .zero)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        await model.library.open([item])
        let original = try XCTUnwrap(model.library.entry(item.id))
        XCTAssertNotNil(original.audio)
        model.library.reversed.set(.init(video: nil, audio: original.audio, assets: [original.asset]), for: item.id)

        // Force analysis invalidation to fail after the replacement tracks have loaded.
        let blocker = model.analysisFolder.appendingPathComponent(HighlightLibrary.fileName(item.id))
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        let refused = await model.relink(mediaID: item.id, to: replacement)
        XCTAssertNil(refused)
        XCTAssertEqual(model.rootProject, project)
        XCTAssertTrue(model.library.entry(item.id)?.asset === original.asset)
        XCTAssertNotNil(model.library.reversed.entry(item.id))

        try FileManager.default.removeItem(at: blocker)
        let changes = await model.relink(mediaID: item.id, to: replacement)
        XCTAssertNotNil(changes)
        let updated = try XCTUnwrap(model.library.entry(item.id))
        XCTAssertNotEqual(updated.asset.url, original.asset.url)
        XCTAssertNotNil(updated.audio)
        XCTAssertNil(model.library.reversed.entry(item.id))
        let detected = Transcript(mediaID: item.id, locale: "en", words: [], speakers: ["Replacement"])
        try model.transcripts.saveDetected([item.id: detected], streams: [item.id: [0]], chosen: [item.id])
        model.undo()
        XCTAssertTrue(model.library.entry(item.id)?.asset === original.asset)
        XCTAssertNil(model.transcripts.transcript(item.id))
        XCTAssertNil(model.transcripts.sourceStreams(item.id))
        model.redo()
        XCTAssertTrue(model.library.entry(item.id)?.asset === updated.asset)
        XCTAssertEqual(model.transcripts.transcript(item.id), detected)
        XCTAssertEqual(model.transcripts.confirmedMicrophones[item.id], [0])

        // A second window made a correction before Undo. Neither side may move.
        let other = TranscriptStore(folder: model.transcripts.folder)
        var corrected = detected
        corrected.speakers = ["Guest"]
        try other.save(corrected)
        model.undo()
        XCTAssertTrue(model.library.entry(item.id)?.asset === updated.asset)
        XCTAssertFalse(model.canRedo)
        XCTAssertEqual(TranscriptStore(folder: other.folder).transcript(item.id), corrected)
    }
}
