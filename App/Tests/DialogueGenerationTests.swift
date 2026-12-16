import AVFoundation
import EditorCore
import XCTest
@testable import Editor

/// Exercise the editor's actual publication boundary without requesting speech
/// permission or depending on any particular language pack or face detection.
final class DialogueGenerationTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    @MainActor
    private func session() throws -> (EditorModel, Track, Transcript) {
        let store = ProjectStore(root: root)
        var project = try store.create(name: "Saved dialogue")
        let mic = MediaItem(name: "Take", kind: .audio, fileName: "voice.wav", duration: Time(seconds: 5), hasAudio: true)
        project.media = [mic]
        try project.insert(media: mic.id, inTrack: project.audioTracks[0].id, at: .zero)
        let track = try project.addCaptions([(text: "Earlier edit", range: TimeRange(start: .zero, duration: mic.duration))])
        let earlier = try XCTUnwrap(project.track(track))
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        let file = Transcript(mediaID: mic.id, locale: "en", words: [
            TranscriptWord(text: "Déjà vu!", start: Time(seconds: 0.1), duration: Time(seconds: 0.6), speaker: 0),
            TranscriptWord(text: "Really?", start: Time(seconds: 0.8), duration: Time(seconds: 0.4), speaker: 1)
        ])
        try model.transcripts.save(file, streams: [0])
        return (model, earlier, file)
    }

    /// Keep publication behind a real editor drag. The follow stage persists
    /// through the wait, so the test doesn't have to race the detached worker.
    @MainActor
    private func pending(_ model: EditorModel, hiding earlier: Track) async throws -> Task<Bool, Never> {
        model.beginDrag()
        let job = Task { @MainActor in
            await model.generateTranscriptCaptions(style: GameDialogue.preset.style,
                                                    hiding: [earlier], followSpeaker: true)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !model.captionProgress.isFollowing, ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard model.captionProgress.isFollowing else {
            job.cancel()
            model.cancelDrag()
            _ = await job.value
            throw CaptionGeneration.Issue(reason: "Follow stage did not start. \(model.message ?? "")")
        }
        XCTAssertTrue(model.captionProgress.isRunning)
        XCTAssertTrue(model.captionProgress.isPlacing)
        XCTAssertEqual(model.project.captionTracks, [earlier])
        return job
    }

    @MainActor
    private func assertIdle(_ model: EditorModel, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(model.captionProgress.isRunning, file: file, line: line)
        XCTAssertFalse(model.captionProgress.isPreparingAudio, file: file, line: line)
        XCTAssertFalse(model.captionProgress.isFollowing, file: file, line: line)
        XCTAssertFalse(model.captionProgress.isPlacing, file: file, line: line)
        XCTAssertEqual(model.captionProgress.fraction, 0, file: file, line: line)
    }

    @MainActor
    func testCancellingFollowWhileASecondRequestAndDragArePendingKeepsTheOriginal() async throws {
        let (model, earlier, file) = try session()
        defer { model.close() }
        let original = model.project
        for cancelTask in [true, false] {
            let job = try await pending(model, hiding: earlier)
            let overlapping = await model.generateTranscriptCaptions(style: GameDialogue.preset.style)
            XCTAssertFalse(overlapping)
            if cancelTask { job.cancel() } else { model.cancelCaptions() }
            model.endDrag("Finish inspection")
            let added = await job.value
            XCTAssertFalse(added)
            assertIdle(model)
            XCTAssertEqual(model.project, original)
            XCTAssertEqual(model.transcripts.all, [file.mediaID: file])
            XCTAssertFalse(model.canUndo)
        }
        let retried = await model.generateTranscriptCaptions(style: GameDialogue.preset.style,
                                                            hiding: [earlier], followSpeaker: true)
        XCTAssertTrue(retried)
        assertIdle(model)
        let made = try XCTUnwrap(model.project.captionTracks.first { !$0.hidden })
        XCTAssertEqual(made.clips.compactMap { $0.title?.outline }, [GameDialogue.palette[0], GameDialogue.palette[1]])
        XCTAssertTrue(made.clips.allSatisfy { $0.transform.y == GameDialogue.preset.style.verticalPosition })
        XCTAssertTrue(model.project.track(earlier.id)?.hidden == true)
        XCTAssertTrue(model.project.problems().isEmpty)
        let complete = model.project
        let repeated = await model.generateTranscriptCaptions(style: GameDialogue.preset.style, followSpeaker: true)
        XCTAssertFalse(repeated)
        XCTAssertEqual(model.project, complete)
        XCTAssertTrue(model.message?.contains("already exist") == true)
        model.undo()
        XCTAssertEqual(model.project, original)
        XCTAssertFalse(model.canUndo)
    }

    @MainActor
    func testSecondWindowChangesTranscriptDuringFollowAndNoPreparedTitlesEscape() async throws {
        let (model, earlier, original) = try session()
        defer { model.close() }
        let before = model.project
        let job = try await pending(model, hiding: earlier)
        defer { job.cancel(); model.cancelDrag() }
        let other = TranscriptStore(folder: model.transcripts.folder, media: before.media)
        var changed = original
        changed.words[1].text = "Changed!"
        try other.save(changed)
        model.endDrag("Finish inspection")
        let added = await job.value
        XCTAssertFalse(added)
        assertIdle(model)
        XCTAssertTrue(model.message?.lowercased().contains("transcript") == true)
        XCTAssertEqual(model.project, before)
        XCTAssertFalse(model.canUndo)
        XCTAssertEqual(model.transcripts.all[original.mediaID], original)
        let reopened = TranscriptStore(folder: model.transcripts.folder, media: before.media)
        XCTAssertEqual(reopened.all[original.mediaID], changed)
        XCTAssertEqual(reopened.sourceStreams(original.mediaID), [0])
    }

    @MainActor
    func testAnInterveningEditSurvivesRejectedPlacement() async throws {
        let (model, earlier, _) = try session()
        defer { model.close() }
        let original = model.project
        let job = try await pending(model, hiding: earlier)
        XCTAssertTrue(model.edit("Master") { try $0.setMasterVolume(0.7) })
        model.endDrag("Master")
        let edited = model.project
        let added = await job.value
        XCTAssertFalse(added)
        assertIdle(model)
        XCTAssertEqual(model.project, edited)
        XCTAssertEqual(model.project.masterVolume, 0.7)
        XCTAssertEqual(model.project.captionTracks, [earlier])
        model.undo()
        XCTAssertEqual(model.project, original)
        XCTAssertFalse(model.canUndo)
    }

    @MainActor
    func testShowMatchingDialogueKeepsTheExistingTitlesAndTheirMedia() async throws {
        let (model, earlier, _) = try session()
        defer { model.close() }
        let added = await model.generateTranscriptCaptions(style: GameDialogue.preset.style)
        XCTAssertTrue(added)
        let both = model.project
        XCTAssertEqual(both.captionTracks.count, 2)
        let visible = try XCTUnwrap(both.captionTracks.first { $0.id != earlier.id })
        let combined = await model.generateTranscriptCaptions(style: GameDialogue.preset.style,
                                                              hiding: both.captionTracks, followSpeaker: true)
        XCTAssertTrue(combined)
        XCTAssertEqual(model.project.media, both.media)
        XCTAssertEqual(model.project.captionTracks.filter { !$0.hidden }, [visible])
        XCTAssertEqual(model.project.captionTracks.count, 2)
        model.undo()
        XCTAssertEqual(model.project, both)
    }

    @MainActor
    func testUnavailableAudioSelectionDoesNotStartSpeechOrReplaceTheExistingTrack() async throws {
        let (model, earlier, file) = try session()
        defer { model.close() }
        let original = model.project
        let made = await model.generateCaptions(style: GameDialogue.preset.style, listenTo: .tracks([earlier.id]),
                                                onDeviceOnly: true, hiding: [earlier], followSpeaker: true)
        XCTAssertFalse(made)
        assertIdle(model)
        XCTAssertNotNil(model.message)
        XCTAssertEqual(model.project, original)
        XCTAssertEqual(model.transcripts.all[file.mediaID], file)
        XCTAssertFalse(model.canUndo)
    }

    func testReverseNeedsOnlyRoutedStreamsAndUsesTheChosenTrackOverItsMuteSwitch() throws {
        var project = Project(name: "Reverse capture")
        var item = MediaItem(name: "Replay", kind: .video, fileName: "capture.mov", duration: Time(seconds: 2),
                             width: 640, height: 360, frameRate: .fps30, hasAudio: true)
        item.audioStreams = [MediaAudioStream(index: 0, trackID: 11, name: "Game"),
                             MediaAudioStream(index: 1, trackID: 22, name: "Mic")]
        project.media = [item]
        let video = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero, streams: .separate)
        XCTAssertTrue(CaptionInputs.reverseAudio(in: project).isEmpty)
        _ = try project.setReversed(video.id, true)
        XCTAssertEqual(CaptionInputs.reverseAudio(in: project), [item.id: [0, 1]])
        XCTAssertEqual(CaptionInputs.reverseAudio(in: project.captionListening(.automatic)), [item.id: [1]])
        let track = try XCTUnwrap(project.audioTracks.first { $0.clips.first?.audioStreamIndex == 1 })
        let t = try XCTUnwrap(project.tracks.firstIndex(where: { $0.id == track.id }))
        project.tracks[t].muted = true
        XCTAssertEqual(CaptionInputs.reverseAudio(in: project), [item.id: [0]])
        let selected = CaptionAudioChoice.tracks([track.id])
        XCTAssertEqual(CaptionInputs.reverseAudio(in: project.captionListening(selected)), [item.id: [1]])
        project.tracks[t].clips[0].volume = 0
        XCTAssertTrue(CaptionInputs.reverseAudio(in: project.captionListening(selected)).isEmpty)
        project.tracks[t].clips[0].keyframes.volume = [Keyframe(time: .zero, value: 1)]
        XCTAssertEqual(CaptionInputs.reverseAudio(in: project.captionListening(selected)), [item.id: [1]])
        project.tracks[t].clips[0].isEnabled = false
        XCTAssertTrue(CaptionInputs.reverseAudio(in: project.captionListening(selected)).isEmpty)
        project.tracks[t].clips[0].isEnabled = true
        project.tracks[t].muted = false
        _ = try project.mergeAudioStreams(video.id)
        XCTAssertEqual(CaptionInputs.reverseAudio(in: project), [item.id: [0, 1]])
    }

    @MainActor
    func testInstalledReverseIsPinnedAcrossRebuildAndSamePathRecordingReplacement() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = MediaLibrary(folder: root.appendingPathComponent("Media"))
        let file = root.appendingPathComponent("voice.m4a")
        try SampleMedia.makeTone(at: file, seconds: 1)
        let item = try await library.importFile(at: file)
        var project = Project(name: "Reverse")
        project.media = [item]
        let clip = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero)
        _ = try project.setReversed(clip.id, true)
        let entry = try XCTUnwrap(library.entry(item.id))
        // Reinstall the same test tone to isolate the reverse load identity.
        func install() throws {
            var copy = ReversedMedia.Copy(video: nil, audio: try XCTUnwrap(entry.audio), assets: [entry.asset])
            copy.sourceTrackIDs = entry.streams.map { Int($0.trackID) }
            copy.sourceRevision = try XCTUnwrap(entry.fileIdentity)
            copy.sourceLength = item.duration
            XCTAssertTrue(library.installReversed(copy, for: item))
        }
        func inputs() async throws -> AudioScanSources {
            let sources = AudioScanSources(library)
            _ = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: nil, measuredSources: sources))
            let ready = await sources.isCurrent(all: true)
            XCTAssertTrue(ready)
            return sources
        }
        try install()
        let recorded = try await inputs()
        try install()
        let rebuilt = await recorded.isCurrent(all: true)
        XCTAssertFalse(rebuilt)
        let next = try await inputs()
        let url = library.url(item)
        try Data(contentsOf: url).write(to: url, options: .atomic)
        let replaced = await next.isCurrent(all: true)
        XCTAssertFalse(replaced)
    }
}
