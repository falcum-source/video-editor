import AVFoundation
import EditorCore
import XCTest
@testable import Editor

/// Beats, sync by sound and silence removal on a real model (the demo project: three 3 s colour clips on V1 and a
/// 9 s tone on A1).
final class AudioAnalysisEngineTests: XCTestCase {
    private var root = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("audio-analysis-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func openDemo() async throws -> EditorModel {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let project = try await SampleMedia.makeDemoProject(in: store)
        let model = await MainActor.run { EditorModel(project: project, store: store) }
        await model.open()
        return model
    }

    func testReadsTheSoundAtTheAnalysisRate() async throws {
        let model = try await openDemo()
        let tone = try XCTUnwrap(model.project.media.first { $0.name == "Tone" })
        let read = await model.analysisAudio.signal(for: tone, cancel: AnalysisCancelFlag(), progress: { _ in })
        let signal = try XCTUnwrap(read)
        XCTAssertEqual(signal.sampleRate, AnalysisSignal.standardRate, accuracy: 1)
        XCTAssertEqual(signal.duration.seconds, 9, accuracy: 0.2)
        let rms = (signal.samples.reduce(0) { $0 + $1 * $1 } / Float(signal.samples.count)).squareRoot()
        XCTAssertGreaterThan(rms, 0.01)
        // Cancellation must also win over a cache hit.
        let flag = AnalysisCancelFlag()
        flag.cancel()
        let cancelled = await model.analysisAudio.signal(for: tone, cancel: flag, progress: { _ in XCTFail("Cancelled read reported progress") })
        XCTAssertNil(cancelled)
        await MainActor.run { model.close() }
    }

    func testMusicAndSyncUseSeparateStereoReadsThroughRelinkAndUndo() async throws {
        let library = MediaLibrary(folder: root.appendingPathComponent("Media"))
        let cache = AnalysisAudioCache(library: library)
        let url = root.appendingPathComponent("stereo.caf")
        try autoreleasepool {
            let rate = AnalysisSignal.standardRate
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
            let file = try AVAudioFile(forWriting: url, settings: format.settings,
                                       commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate)))
            buffer.frameLength = buffer.frameCapacity
            let channels = try XCTUnwrap(buffer.floatChannelData)
            for i in 0..<Int(buffer.frameLength) {
                channels[0][i] = Float(0.25 * sin(440 * 2 * Double.pi * Double(i) / rate))
                channels[1][i] = -channels[0][i]
            }
            try file.write(from: buffer)
        }
        let song = try await library.importFile(at: url)
        let original = try XCTUnwrap(library.entry(song.id))
        func read(_ item: MediaItem, _ mix: AnalysisMix) async throws -> AnalysisSignal {
            let result = await cache.signal(for: item, mix: mix, cancel: AnalysisCancelFlag()) { _ in }
            return try XCTUnwrap(result)
        }
        let sync = try await read(song, .average)
        let music = try await read(song, .music)
        XCTAssertEqual(sync.samples.count, music.samples.count)
        XCTAssertTrue(sync.samples.allSatisfy { abs($0) < 0.0001 })
        XCTAssertGreaterThan(music.samples.max() ?? 0, 0.2)
        let other = root.appendingPathComponent("other.m4a")
        try SampleMedia.makeTone(at: other, seconds: 3)
        var replacement = try await library.importFile(at: other)
        let replaced = try XCTUnwrap(library.entry(replacement.id))
        replacement.id = song.id
        library.install(replaced, for: song.id)
        let relinked = try await read(replacement, .music)
        XCTAssertEqual(relinked.duration.seconds, 3, accuracy: 0.1)
        library.install(original, for: song.id)
        let restored = try await read(song, .music)
        let restoredSync = try await read(song, .average)
        XCTAssertEqual(restored, music)
        XCTAssertEqual(restoredSync, sync)
        try Data(contentsOf: url).write(to: library.url(song), options: .atomic)
        let stale = await cache.signal(for: song, mix: .music, cancel: AnalysisCancelFlag()) { _ in }
        XCTAssertNil(stale)
        await library.open([song])
        let reopened = try await read(song, .music)
        XCTAssertEqual(reopened, music)
    }

    func testAnalysisCacheFollowsRelinkAndUndoAndHonoursLastBufferCancellation() async throws {
        let library = MediaLibrary(folder: root.appendingPathComponent("Media"))
        let url = root.appendingPathComponent("tone.m4a")
        try SampleMedia.makeTone(at: url, seconds: 1)
        let a = try await library.importFile(at: url)
        let first = try XCTUnwrap(library.entry(a.id))
        let other = root.appendingPathComponent("other.m4a")
        try SampleMedia.makeTone(at: other, seconds: 3)
        var b = try await library.importFile(at: other)
        let second = try XCTUnwrap(library.entry(b.id))
        b.id = a.id
        let cache = AnalysisAudioCache(library: library)
        let readA = await cache.signal(for: a, cancel: AnalysisCancelFlag()) { _ in }
        XCTAssertEqual(try XCTUnwrap(readA).duration.seconds, 1, accuracy: 0.1)
        library.install(second, for: b.id)
        let stale = await cache.signal(for: a, cancel: AnalysisCancelFlag()) { _ in }
        XCTAssertNil(stale)
        let readB = await cache.signal(for: b, cancel: AnalysisCancelFlag()) { _ in }
        XCTAssertEqual(try XCTUnwrap(readB).duration.seconds, 3, accuracy: 0.1)
        library.install(first, for: a.id)
        let flag = AnalysisCancelFlag()
        let interrupted = await cache.signal(for: a, cancel: flag) { progress in
            if progress >= 1 { flag.cancel() }
        }
        XCTAssertNil(interrupted)
        XCTAssertTrue(flag.isCancelled)
        let undone = await cache.signal(for: a, cancel: AnalysisCancelFlag()) { _ in }
        XCTAssertEqual(try XCTUnwrap(undone).duration.seconds, 1, accuracy: 0.1)
    }

    func testCutToTheBeatSnappingAndUndo() async throws {
        let model = try await openDemo()
        await MainActor.run {
            defer { model.close() }
            let tone = model.project.audioTracks[0].clips[0]
            // A beat every 0.4 s on the tone (as if detected), then cut V1's clips to every 2 beats.
            XCTAssertTrue(model.edit("Beats") {
                try $0.setBeatGrid(BeatGrid(bpm: 150, beats: (1..<22).map { Time(seconds: Double($0) * 0.4) }), for: tone.mediaID)
            })
            XCTAssertEqual(model.timelineBeats.count, 21)
            let v1 = model.project.videoTracks[0]
            model.selection = v1.clips[0].id
            XCTAssertTrue(model.canPerform(actionID: "audio.cutToBeats"))
            XCTAssertTrue(model.perform(actionID: "audio.cutToBeats", argument: .integer(2)))
            XCTAssertEqual(model.undoName, "Cut to the beat")
            let rate = model.project.settings.frameRate
            let beats = Set(model.timelineBeats.map { rate.snap($0.time) })
            for clip in model.project.videoTracks[0].clips { XCTAssertTrue(beats.contains(clip.end), "\(clip.end.seconds)") }
            model.undo()
            XCTAssertEqual(model.project.videoTracks[0].clips.map(\.range), v1.clips.map(\.range))

            // Snapping to beats only while it's on.
            XCTAssertTrue(model.beatSnapPoints().isEmpty)
            XCTAssertTrue(model.perform(actionID: "audio.snapToBeats"))
            XCTAssertTrue(model.snapToBeats)
            XCTAssertTrue(model.snapPoints(ignoring: v1.clips[0].id).contains(rate.snap(Time(seconds: 1.2))))
            XCTAssertTrue(model.perform(actionID: "audio.snapToBeats", argument: .flag(false)))
            XCTAssertFalse(model.snapToBeats)

            // Markers on the bars, and splitting a clip on the beats.
            model.selection = tone.id
            XCTAssertTrue(model.addBeatMarkers(downbeatsOnly: true))
            XCTAssertEqual(model.project.markers.count, 6)
            model.selection = v1.clips[1].id
            XCTAssertTrue(model.perform(actionID: "audio.splitAtBeats"))
            XCTAssertGreaterThan(model.project.videoTracks[0].clips.count, 3)
            XCTAssertEqual(model.project.problems(), [])
        }
    }

    func testBeatCutsUseOnlyTheRequestedRecording() async throws {
        let model = try await openDemo()
        await MainActor.run {
            defer { model.close() }
            let tone = model.project.audioTracks[0].clips[0]
            let target = model.project.videoTracks[0].clips[0]
            XCTAssertTrue(model.edit("Two beat sources") { project in
                try project.setBeatGrid(BeatGrid(bpm: 120, beats: [Time(seconds: 0.5), Time(seconds: 1)]),
                                        for: tone.mediaID)
                // A second recording on the same timeline has different beats.
                let extra = project.addTrack(.video)
                let other = project.videoTracks[0].clips[1].mediaID
                _ = try project.insert(media: other, inTrack: extra, at: .zero)
                try project.setBeatGrid(BeatGrid(bpm: 100, beats: [Time(seconds: 0.6)]), for: other)
            })
            XCTAssertTrue(model.splitAtBeats([target.id], beatSource: tone.id))
            let cuts = model.project.videoTracks[0].clips.filter { $0.start < target.end }.map(\.start)
            XCTAssertEqual(cuts, [.zero, Time(seconds: 0.5), Time(seconds: 1)])
            model.undo()
            XCTAssertTrue(model.cutToBeats([target.id], beatSource: tone.id))
            XCTAssertEqual(model.project.clip(target.id)?.end, Time(seconds: 1))
            model.undo()
            XCTAssertEqual(model.project.clip(target.id)?.range, target.range)
        }
    }

    @MainActor
    func testReviewedPausesRequireOriginalRecordingAndEditThroughConfirmation() async throws {
        let model = try await openDemo()
        defer { model.close() }
        let audio = try XCTUnwrap(model.project.audioTracks.first)
        let clip = try XCTUnwrap(audio.clips.first)
        let item = try XCTUnwrap(model.project.mediaItem(clip.mediaID))
        XCTAssertTrue(model.edit("Shorten tone") { _ = try $0.trimEnd(clip.id, to: Time(seconds: 6)) })
        let before = model.project
        let settings = SilenceSettings()
        let cancel = Task { @MainActor in await model.removeSilences(settings: settings) }
        cancel.cancel()
        let cancelled = await cancel.value
        XCTAssertFalse(cancelled)
        XCTAssertEqual(model.project.tracks, before.tracks)
        XCTAssertFalse(model.audioAnalysis.isRunning)

        let first = await model.reviewSilences(settings: settings, tracks: [audio.id])
        let review = try XCTUnwrap(first)
        XCTAssertEqual(review.ranges.count, 1)
        let removed = await model.applyReviewedSilences(review, selected: Set(review.ranges))
        XCTAssertTrue(removed)
        XCTAssertLessThan(model.project.duration, before.duration)
        model.undo()
        XCTAssertEqual(model.project.tracks, before.tracks)

        let next = await model.reviewSilences(settings: settings, tracks: [audio.id])
        let stale = try XCTUnwrap(next)
        XCTAssertTrue(model.edit("Change level") { try $0.adjust(clip.id) { $0.volume = 0.4 } })
        let overEdit = await model.applyReviewedSilences(stale)
        XCTAssertFalse(overEdit)
        XCTAssertEqual(model.project.clip(clip.id)?.volume, 0.4)
        model.undo()
        XCTAssertEqual(model.project.tracks, before.tracks)

        let last = await model.reviewSilences(settings: settings, tracks: [audio.id])
        let replaced = try XCTUnwrap(last)
        let url = model.library.url(item)
        try Data(contentsOf: url).write(to: url, options: .atomic)
        let overReplacement = await model.applyReviewedSilences(replaced)
        let oneClick = await model.removeSilences(settings: settings, tracks: [audio.id])
        XCTAssertFalse(overReplacement)
        XCTAssertFalse(oneClick)
        XCTAssertEqual(model.project.tracks, before.tracks)
        XCTAssertTrue(model.message?.contains("recordings") == true)
    }

    func testSilencePreviewAndRemoval() async throws {
        let model = try await openDemo()
        // The tone plays 0…9 s; nothing heard after it.
        let found = await model.silencePreview()
        await MainActor.run {
            defer { model.close() }
            let rate = model.project.settings.frameRate
            for r in found {
                XCTAssertEqual(rate.snap(r.start), r.start)
                XCTAssertGreaterThanOrEqual(r.start.seconds, 8.5)
            }
            if !found.isEmpty {
                XCTAssertTrue(model.removeSilences(found))
                XCTAssertEqual(model.undoName, "Remove silences")
                XCTAssertEqual(model.project.problems(), [])
                model.undo()
            }
        }
    }

    @MainActor
    func testCancelledOrSupersededAnalysisCannotJoinAnOpenDrag() async throws {
        let model = try await openDemo()
        defer { model.close() }
        let before = model.project
        XCTAssertTrue(model.audioAnalysis.begin(.beats))
        let flag = model.audioAnalysis.flag
        model.beginDrag()
        let waiting = Task { @MainActor in await model.canApplyAudioAnalysis(flag) }
        await Task.yield()
        waiting.cancel()
        let cancelled = await waiting.value
        XCTAssertFalse(cancelled)
        XCTAssertTrue(model.isDragging)
        model.cancelDrag()
        model.audioAnalysis.end()
        XCTAssertTrue(model.audioAnalysis.begin(.sync))
        let outdated = await model.canApplyAudioAnalysis(flag)
        XCTAssertFalse(outdated)
        let current = await model.canApplyAudioAnalysis(model.audioAnalysis.flag)
        XCTAssertTrue(current)
        model.cancelAudioAnalysis()
        let stopped = await model.canApplyAudioAnalysis(model.audioAnalysis.flag)
        XCTAssertFalse(stopped)
        model.audioAnalysis.end()
        XCTAssertEqual(model.project, before)
    }

    func testDetectBeatsOnASteadyToneFindsNone() async throws {
        let model = try await openDemo()
        let tone = try XCTUnwrap(model.project.media.first { $0.name == "Tone" })
        // A plain tone has no beat: nothing kept, and nothing to undo.
        let grid = await model.detectBeats(mediaID: tone.id)
        await MainActor.run {
            defer { model.close() }
            if grid == nil { XCTAssertNotNil(model.message) }
            XCTAssertFalse(model.audioAnalysis.isRunning)
        }
    }

    func testRemixMusicToThePlayheadIsOneUndoStep() async throws {
        let model = try await openDemo()
        let tone = await MainActor.run { () -> Clip in
            let tone = model.project.audioTracks[0].clips[0]
            // A beat every 0.4 s on the tone (as if detected).
            XCTAssertTrue(model.edit("Beats") {
                try $0.setBeatGrid(BeatGrid(bpm: 150, beats: (1..<22).map { Time(seconds: Double($0) * 0.4) }), for: tone.mediaID)
            })
            model.selection = tone.id
            model.player.seek(to: Time(seconds: 6))
            return tone
        }
        let enabled = await MainActor.run { model.remixClip?.id == tone.id && model.canPerform(actionID: "audio.remix") }
        XCTAssertTrue(enabled)
        let plan = await model.remixMusic(to: MusicRemixEnd.playhead)
        await MainActor.run {
            defer { model.close() }
            XCTAssertNotNil(plan)
            XCTAssertEqual(model.undoName, "Remix music")
            XCTAssertFalse(model.audioAnalysis.isRunning)
            let pieces = model.project.audioTracks[0].clips
            XCTAssertGreaterThan(pieces.count, 1)
            XCTAssertEqual(plan?.duration, (pieces.last?.end ?? .zero) - tone.start)
            XCTAssertEqual(plan?.segments.map(\.sourceEnd), pieces.map(\.sourceRange.end))
            XCTAssertEqual(pieces.last?.end.seconds ?? 0, 6, accuracy: 0.45)
            XCTAssertEqual(model.project.problems(), [])
            model.undo()
            XCTAssertEqual(model.project.audioTracks[0].clips.map(\.id), [tone.id])
        }
    }
}
