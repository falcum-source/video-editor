import EditorCore
import XCTest
@testable import Editor

final class TrimmedArchiveTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func recording(_ name: String) -> MediaItem {
        MediaItem(name: name, kind: .audio, fileName: name + ".m4a", duration: Time(seconds: 4), hasAudio: true)
    }

    func testProjectOnlyAndMissingFilesKeepCorrectionsAndConfirmedMicrophones() async throws {
        let source = root.appendingPathComponent("Source")
        let item = recording("Interview")
        var project = Project(name: "Interview")
        project.media = [item]
        let store = TranscriptStore(folder: source.appendingPathComponent("Transcripts"), media: project.media)
        let word = TranscriptWord(text: "Corrected", start: .zero, duration: Time(seconds: 1), speaker: 0)
        let words = Transcript(mediaID: item.id, locale: "en", words: [word], speakers: ["Kai"])
        try store.saveDetected([item.id: words], streams: [item.id: [0]], chosen: [item.id])
        for mode in [ArchiveMediaMode.none, .all] {
            let archive = try await ProjectArchiver.export(project, from: source,
                to: root.appendingPathComponent(mode.rawValue + ".destinova"), options: ArchiveOptions(media: mode))
            let result = try ProjectArchiver.unpack(archive.url, intoProjectsFolder: root)
            let folder = root.appendingPathComponent(result.projectID.uuidString)
            let restored = try ProjectFile.decode(Data(contentsOf: folder.appendingPathComponent(ProjectArchive.projectPath)))
            XCTAssertEqual(restored.mediaItem(item.id)?.fileName, "")
            let copy = TranscriptStore(folder: folder.appendingPathComponent("Transcripts"), media: restored.media)
            XCTAssertEqual(copy.transcript(item.id), words)
            XCTAssertEqual(copy.confirmedMicrophones[item.id], [0])
            try copy.checkCurrent([item.id])
        }
        try store.checkCurrent([item.id])

        // A relink changed the source after the export captured its project.
        project.media[0].fileName = "replacement.m4a"
        do {
            _ = try await ProjectArchiver.export(project, from: source, to: root.appendingPathComponent("Stale.destinova"),
                                                 options: ArchiveOptions(media: .none))
            XCTFail("A stale transcript must never be attached to a different recording")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadCorruptFile)
        }
    }

    func testTrimmedArchiveRestoresChosenMicrophoneAndOnlyRelevantSideFiles() async throws {
        let files = FileManager.default
        let source = root.appendingPathComponent("Source")
        let media = source.appendingPathComponent(ProjectArchive.mediaFolder)
        try files.createDirectory(at: media, withIntermediateDirectories: true)
        let voice = recording("Voice"), quiet = recording("Quiet"), full = recording("Full"), unused = recording("Unused")
        var project = Project(name: "Interview", settings: ProjectSettings(frameRate: .fps30))
        project.media = [voice, quiet, full, unused]
        let analysis = source.appendingPathComponent(StabilizationLibrary.folderName)
        let highlights = HighlightLibrary()
        let scenes = SceneLibrary()
        for item in project.media {
            try SampleMedia.makeTone(at: media.appendingPathComponent(item.fileName), seconds: 4)
            try highlights.save(HighlightSignals(mediaID: item.id, duration: item.duration), in: analysis)
            // Synthetic per-source signals exercise archive filtering without
            // relying on a video encoder's passthrough trim points.
            let range = TimeRange(start: .zero, duration: item.duration)
            let signal = SceneSignalBuilder(mediaID: item.id, range: range).finish()
            try scenes.save(signal, in: analysis)
        }
        let track = try XCTUnwrap(project.audioTracks.first).id
        let clip = try project.insert(media: voice.id, inTrack: track, at: .zero)
        let other = try project.insert(media: quiet.id, inTrack: track, at: Time(seconds: 4))
        _ = try project.insert(media: full.id, inTrack: track, at: Time(seconds: 8))

        let store = TranscriptStore(folder: source.appendingPathComponent("Transcripts"), media: project.media)
        let spoken = TranscriptWord(text: "secret", start: Time(seconds: 0.25), duration: Time(seconds: 1), speaker: 0)
        let words = Transcript(mediaID: voice.id, locale: "en", words: [spoken], speakers: ["Guest"])
        try store.saveDetected([voice.id: words], streams: [voice.id: [0]], chosen: [voice.id])
        for item in [quiet, full, unused] {
            let intro = TranscriptWord(text: "Intro", start: .zero, duration: Time(seconds: 0.2))
            try store.save(Transcript(mediaID: item.id, locale: "en", words: [intro]), streams: [0])
        }
        let rules = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let hit = try XCTUnwrap(project.censorHits(store.all, cleanup: rules).first)
        let pcm = WordCensor.encode([0.1, -0.4, 0.2], reverse: true)
        try project.autoCensor(store.all, choices: [hit.id: .reverse], cleanup: rules, pitch: 880, level: 0.5,
                               replacements: [hit.id: [0: pcm]])
        // Project only omits the files, but keeps the original word and
        // reversible speech in the editable decision. Warn before sharing it.
        let decisions = try await ProjectArchiver.export(project, from: source,
            to: root.appendingPathComponent("Decisions.destinova"), options: ArchiveOptions(media: .none))
        let copy = try ProjectArchiver.unpack(decisions.url, intoProjectsFolder: root)
        let copied = root.appendingPathComponent(copy.projectID.uuidString)
        let saved = try ProjectFile.decode(Data(contentsOf: copied.appendingPathComponent(ProjectArchive.projectPath)))
        XCTAssertTrue(saved.media.allSatisfy { $0.fileName.isEmpty })
        XCTAssertEqual(saved.clip(clip.id)?.censors?.first?.replacement, pcm)
        let savedWords = TranscriptStore(folder: copied.appendingPathComponent("Transcripts"))
        XCTAssertEqual(savedWords.transcript(voice.id)?.words.first?.text, "secret")
        for placed in [clip, other] {
            try project.trimStart(placed.id, to: placed.start + Time(seconds: 1))
            try project.trimEnd(placed.id, to: placed.start + Time(seconds: 3))
        }
        let archive = try await ProjectArchiver.export(project, from: source, to: root.appendingPathComponent("Cut.destinova"),
                                                        options: ArchiveOptions(media: .trimmed, handle: Time(seconds: 0.5)))
        XCTAssertEqual(archive.manifest.media.first { $0.mediaID == voice.id }?.sourceOffset, Time(seconds: 0.5))
        XCTAssertTrue(archive.notes.contains { $0.contains("muted") })
        let result = try ProjectArchiver.unpack(archive.url, intoProjectsFolder: root)
        let folder = root.appendingPathComponent(result.projectID.uuidString)
        let reopened = try ProjectFile.decode(Data(contentsOf: folder.appendingPathComponent(ProjectArchive.projectPath)))
        let transcripts = folder.appendingPathComponent("Transcripts")
        let cutData = try Data(contentsOf: transcripts.appendingPathComponent(voice.id.uuidString + ".json"))
        let cut = try JSONDecoder().decode(StoredTranscript.self, from: cutData)
        XCTAssertEqual(cut.source, reopened.mediaItem(voice.id)?.fileName)
        XCTAssertNotEqual(cut.source, voice.fileName)
        let restored = TranscriptStore(folder: transcripts, media: reopened.media)
        XCTAssertEqual(restored.confirmedMicrophones, [voice.id: [0]])
        XCTAssertEqual(restored.sourceStreams(full.id), [0])
        XCTAssertNil(restored.transcript(unused.id))
        XCTAssertNil(restored.transcript(quiet.id))
        XCTAssertEqual(reopened.untranscribedMedia(restored.all), [quiet.id])
        let word = try XCTUnwrap(restored.transcript(voice.id)?.words.first)
        XCTAssertEqual(word.range, TimeRange(start: .zero, duration: Time(seconds: 0.75)))
        XCTAssertEqual(word.speaker, 0)
        XCTAssertEqual(word.text, "secret")
        let edit = try XCTUnwrap(reopened.clip(clip.id)?.censors?.first)
        XCTAssertEqual(edit.sound, .mute)
        XCTAssertEqual(edit.source, word.range)
        XCTAssertNil(edit.replacement)
        let imported = folder.appendingPathComponent(StabilizationLibrary.folderName)
        for item in [voice, quiet, unused] { XCTAssertNil(highlights.signals(for: item.id, in: imported)) }
        XCTAssertNotNil(highlights.signals(for: full.id, in: imported))
        for item in [voice, quiet, unused] { XCTAssertNil(scenes.signal(for: item.id, in: imported)) }
        XCTAssertNotNil(scenes.signal(for: full.id, in: imported))

        // A longer handle keeps the whole word, even though the file is still cut.
        let wider = try await ProjectArchiver.export(project, from: source, to: root.appendingPathComponent("Wide.destinova"),
                                                      options: ArchiveOptions(media: .trimmed, handle: Time(seconds: 0.9)))
        XCTAssertFalse(wider.notes.contains { $0.contains("muted") })
        let widerCopy = try ProjectArchiver.unpack(wider.url, intoProjectsFolder: root)
        let widerFolder = root.appendingPathComponent(widerCopy.projectID.uuidString)
        let widerWords = TranscriptStore(folder: widerFolder.appendingPathComponent("Transcripts"))
        XCTAssertEqual(widerWords.sourceStreams(quiet.id), [0])
        XCTAssertEqual(widerWords.confirmedMicrophones, [voice.id: [0]])
        let widerProject = try ProjectFile.decode(Data(contentsOf: widerFolder.appendingPathComponent(ProjectArchive.projectPath)))
        let reversed = try XCTUnwrap(widerProject.clip(clip.id)?.censors?.first)
        XCTAssertEqual(reversed.sound, .reverse)
        XCTAssertEqual(reversed.replacement, pcm)
        XCTAssertEqual(reversed.source, widerWords.transcript(voice.id)?.words.first?.range)
    }
}
