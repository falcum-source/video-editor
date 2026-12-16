import Combine
import EditorCore
import XCTest
@testable import Editor

final class CaptionGapReviewTests: XCTestCase {
    @MainActor
    func testActiveWindowUsesAbsoluteTimeAndRejectsCancelledOrReplacedRuns() async {
        let progress = CaptionProgress()
        let window = SpeechPass.Window(range: TimeRange(start: Time(seconds: 299), duration: Time(seconds: 15)),
                                       checking: false)
        let retry = SpeechPass.Window(range: TimeRange(start: Time(seconds: 304), duration: Time(seconds: 6)),
                                      checking: true)
        func flush() async {
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        }
        XCTAssertTrue(progress.begin())
        let first = progress.windowReporter()
        first(window)
        await flush()
        XCTAssertEqual(progress.listeningWindow, window)
        first(retry)
        await flush()
        XCTAssertEqual(progress.listeningWindow, retry)
        first(window)
        progress.cancel()
        await flush()
        XCTAssertEqual(progress.listeningWindow, retry)
        progress.end()
        XCTAssertNil(progress.listeningWindow)
        XCTAssertTrue(progress.begin())
        first(window)
        await flush()
        XCTAssertNil(progress.listeningWindow)
        let current = progress.windowReporter()
        current(retry)
        let job = Task<Void, Error> { try Task.checkCancellation() }
        progress.attach(job, placing: true)
        await flush()
        XCTAssertNil(progress.listeningWindow)
        progress.end()
    }

    @MainActor
    func testListenFollowsThePlayheadAndStopsOnlyTheCurrentRange() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        let project = try await SampleMedia.makeDemoProject(in: store)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        let playback = CaptionReviewPlayback()
        let first = TimeRange(start: Time(seconds: 1), end: Time(seconds: 3))
        let next = TimeRange(start: Time(seconds: 5), end: Time(seconds: 7))
        playback.toggle(first, in: model)
        XCTAssertNotNil(playback.problem)
        XCTAssertNil(playback.playing)
        await model.open()
        playback.toggle(first, in: model)
        XCTAssertTrue(model.player.isPlaying)
        XCTAssertEqual(model.player.time, first.start)
        XCTAssertEqual(playback.playing, first)
        // Move to the exact boundary without waiting for a real-time decoder.
        model.player.seek(to: first.end)
        playback.toggle(next, in: model)
        XCTAssertEqual(model.player.time, next.start)
        XCTAssertEqual(playback.playing, next)
        XCTAssertNil(playback.problem)
        let stopped = expectation(description: "Review ended when the playhead reached the out point")
        let token = playback.$playing.first { $0 == nil }.sink { _ in stopped.fulfill() }
        model.player.seek(to: next.end)
        await fulfillment(of: [stopped], timeout: 3)
        token.cancel()
        XCTAssertFalse(model.player.isPlaying)
        XCTAssertNil(playback.playing)
        XCTAssertFalse(model.canUndo)
    }

    @MainActor
    func testEmptyListenKeepsActionableTimesWithoutCreatingCaptionsOrPublishingStaleResults() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var project = try store.create(name: "Two passes")
        let media = MediaItem(name: "Video", kind: .video, fileName: "mic.mov", duration: Time(seconds: 56),
                              width: 640, height: 360, frameRate: .fps30, hasAudio: true)
        project.media = [media]
        try project.insert(media: media.id, inTrack: project.videoTracks[0].id, at: .zero)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        let progress = model.captionProgress
        let first = TimeRange(start: Time(seconds: 1), duration: Time(seconds: 3))
        let last = TimeRange(start: Time(seconds: 53), duration: Time(seconds: 3))
        XCTAssertTrue(progress.begin())
        model.message = "No words recognised."
        model.retainRetryGaps([first], for: project, path: [])
        XCTAssertEqual(progress.reviewGaps, [first])
        XCTAssertTrue(model.message?.contains("No words recognised.") == true)
        XCTAssertTrue(model.message?.contains(project.settings.frameRate.timecode(first.start)) == true)
        progress.end()
        XCTAssertTrue(progress.begin())
        var changed = project
        changed.tracks[0].muted = true
        model.retainRetryGaps([last], for: changed, path: [])
        model.retainRetryGaps([last], for: project, path: [UUID()])
        progress.cancel()
        model.retainRetryGaps([last], for: project, path: [])
        progress.end()
        XCTAssertEqual(progress.reviewGaps, [first])
        XCTAssertTrue(progress.begin())
        model.retainRetryGaps([first, last], for: project, path: [])
        progress.end()
        XCTAssertEqual(progress.reviewGaps, [first, last])
        progress.checkedGap(TimeRange(start: first.start, end: last.end))
        XCTAssertEqual(progress.reviewGaps, [first, last])
        XCTAssertTrue(progress.begin())
        progress.checkedGap(first)
        XCTAssertEqual(progress.reviewGaps, [first, last])
        progress.end()
        progress.checkedGap(first)
        XCTAssertEqual(progress.reviewGaps, [last])
        progress.checkedGap(last)
        XCTAssertEqual(progress.reviewCount, 0)
        XCTAssertEqual(model.project, project)
        XCTAssertFalse(model.canUndo)
    }

    @MainActor
    func testCancelPlacementThenRetryAndUndoSavedSpeech() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var project = try store.create(name: "Interview")
        let file = MediaItem(name: "Take", kind: .audio, fileName: "voice.wav", duration: Time(seconds: 9), hasAudio: true)
        project.media = [file]
        try project.insert(media: file.id, inTrack: project.audioTracks[0].id, at: .zero)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        let word = TranscriptWord(text: "Corrected.", start: .zero, duration: Time(seconds: 1), speaker: 2)
        let transcript = Transcript(mediaID: file.id, locale: "en", words: [word])
        try model.transcripts.save(transcript)
        let before = model.project
        let progress = model.captionProgress
        let stop = progress.$isPlacing.filter { $0 }.prefix(1).sink { _ in model.cancelCaptions() }
        let cancelled = await model.generateTranscriptCaptions(style: CaptionStyle())
        stop.cancel()
        XCTAssertFalse(cancelled)
        XCTAssertTrue(progress.isCancelled)
        XCTAssertFalse(progress.isRunning)
        XCTAssertFalse(progress.isPlacing)
        XCTAssertEqual(model.project, before)
        let added = await model.generateTranscriptCaptions(style: CaptionStyle())
        XCTAssertTrue(added)
        XCTAssertEqual(model.project.captionTracks.first?.clips.first?.title?.words.first?.speaker, 2)
        model.undo()
        XCTAssertEqual(model.project, before)
        XCTAssertEqual(model.transcript(of: file.id), transcript)
    }

    @MainActor
    func testBackgroundAndRetireCancelPlacementWithoutPublishingLateCaptions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var project = try store.create(name: "Interrupted")
        let file = MediaItem(name: "Take", kind: .audio, fileName: "mic.wav", duration: Time(seconds: 2), hasAudio: true)
        project.media = [file]
        try project.insert(media: file.id, inTrack: project.audioTracks[0].id, at: .zero)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        let word = TranscriptWord(text: "Saved.", start: .zero, duration: Time(seconds: 1))
        let transcript = Transcript(mediaID: file.id, locale: "en", words: [word])
        try model.transcripts.save(transcript)
        let before = model.project
        let progress = model.captionProgress
        for exiting in [false, true] {
            let stop = progress.$isPlacing.filter { $0 }.prefix(1).sink { _ in
                if exiting { model.retire() } else { model.close() }
            }
            let added = await model.generateTranscriptCaptions(style: CaptionStyle())
            stop.cancel()
            XCTAssertFalse(added)
            XCTAssertTrue(progress.isCancelled)
            XCTAssertFalse(progress.isRunning)
            XCTAssertEqual(model.project, before)
            XCTAssertEqual(model.transcript(of: file.id), transcript)
            XCTAssertFalse(model.canUndo)
            XCTAssertEqual(model.isGone, exiting)
        }
    }

    @MainActor
    func testReviewSurvivesNavigationCancellationAndDuplicateButExpiresOnEditOrSequenceSwitch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var project = try store.create(name: "Voice")
        let file = MediaItem(name: "Take", kind: .audio, fileName: "voice.wav", duration: Time(seconds: 9), hasAudio: true)
        project.media = [file]
        try project.insert(media: file.id, inTrack: project.audioTracks[0].id, at: .zero)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        let word = TranscriptWord(text: "Corrected.", start: Time(seconds: 8), duration: Time(seconds: 0.5))
        let transcript = Transcript(mediaID: file.id, locale: "en", words: [word])
        try model.transcripts.save(transcript)
        XCTAssertTrue(model.captionsFromTranscript())
        let before = model.project
        let progress = model.captionProgress
        let gap = TimeRange(start: Time(seconds: 2), end: Time(seconds: 4))
        progress.rememberGaps([gap], in: model)
        model.select(before.captionTracks.first?.clips.first?.id)
        XCTAssertTrue(progress.begin())
        progress.cancel()
        progress.end()
        XCTAssertFalse(model.captionsFromTranscript())
        XCTAssertTrue(model.message?.contains("already exist") == true)
        XCTAssertEqual(progress.reviewGaps, [gap])
        XCTAssertEqual(model.project, before)
        XCTAssertEqual(model.transcript(of: file.id), transcript)
        model.undo()
        XCTAssertTrue(progress.reviewGaps.isEmpty)
        model.redo()
        XCTAssertTrue(progress.reviewGaps.isEmpty)
        progress.rememberGaps([gap], in: model)
        model.timelinePath = [UUID()]
        XCTAssertTrue(progress.reviewGaps.isEmpty)
        model.timelinePath = []
    }
}
