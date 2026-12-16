import AVFoundation
import Combine
import EditorCore
import XCTest
@testable import Editor

/// Files with several sound tracks (a game recording's game and microphone): import, the timeline built from them,
/// the optimised copy and captions' listening (AudioStreams.swift, CaptionListening.swift).
final class AudioStreamEngineTests: XCTestCase {
    private var root = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("audio-streams-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Made-up media

    /// A two-second QuickTime movie with a picture and two sound tracks: a 440 Hz "Game" track and a 1 kHz "Mic"
    /// track, written with AVAssetWriter (each track copied as it is from files of its own).
    private func gameRecording(micSeconds: Double = 2) async throws -> URL {
        let video = root.appendingPathComponent("picture.mov")
        let game = root.appendingPathComponent("game.m4a"), mic = root.appendingPathComponent("mic.m4a")
        try await SampleMedia.makeVideo(at: video, width: 160, height: 90, seconds: 2, color: SampleMedia.demoRed)
        try SampleMedia.makeTone(at: game, seconds: 2, frequency: 440)
        try SampleMedia.makeTone(at: mic, seconds: micSeconds, frequency: 1000)
        let out = root.appendingPathComponent("match.mov")
        try? FileManager.default.removeItem(at: out)
        let writer = try AVAssetWriter(outputURL: out, fileType: .mov)

        var readers: [AVAssetReader] = []
        var pairs: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
        let sources: [(URL, AVMediaType, String?)] = [(video, .video, nil), (game, .audio, "Game"), (mic, .audio, "Mic")]
        for (url, type, name) in sources {
            let asset = AVURLAsset(url: url)
            let found = try await asset.loadTracks(withMediaType: type)
            let track = try XCTUnwrap(found.first)
            let format = try await track.load(.formatDescriptions).first
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            reader.add(output)
            let input = AVAssetWriterInput(mediaType: type, outputSettings: nil, sourceFormatHint: format)
            input.expectsMediaDataInRealTime = false
            if let name {
                let item = AVMutableMetadataItem()
                item.identifier = .quickTimeUserDataTrackName
                item.value = name as NSString
                input.metadata = [item]
            }
            XCTAssertTrue(writer.canAdd(input))
            writer.add(input)
            readers.append(reader)
            pairs.append((output, input))
        }
        for reader in readers { XCTAssertTrue(reader.startReading()) }
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        // Each track on a queue of its own: the writer interleaves them and waits for the slowest.
        let group = DispatchGroup()
        for (n, (output, input)) in pairs.enumerated() {
            group.enter()
            input.requestMediaDataWhenReady(on: DispatchQueue(label: "test.write.\(n)")) {
                while input.isReadyForMoreMediaData {
                    guard let sample = output.copyNextSampleBuffer() else {
                        input.markAsFinished()
                        group.leave()
                        return
                    }
                    input.append(sample)
                }
            }
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            group.notify(queue: .global()) { done.resume() }
        }
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, String(describing: writer.error))
        return out
    }

    private func importGame() async throws -> (Project, MediaLibrary, MediaItem) {
        let source = try await gameRecording()
        var project = Project(name: "Game")
        let library = MediaLibrary(folder: root.appendingPathComponent("Media", isDirectory: true))
        let item = try await library.importFile(at: source, name: "Match")
        project.media.append(item)
        await library.open(project.media)
        return (project, library, item)
    }

    // MARK: Tests

    @MainActor
    func testDelayedStreamScanUsesOriginalFileWhenRelinkIsUndone() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Delayed scan")
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let original = root.appendingPathComponent("Voice.m4a")
        let replacement = root.appendingPathComponent("Other.m4a")
        try SampleMedia.makeTone(at: original, seconds: 1)
        try SampleMedia.makeTone(at: replacement, seconds: 3)
        var item = try await library.importFile(at: original)
        let expected = try XCTUnwrap(item.audioStreams)
        item.audioStreams = nil // legacy project
        project.media.append(item)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        await model.library.open([item])
        let pending = model.rootProject.media
        let result = await model.relink(mediaID: item.id, to: replacement)
        XCTAssertNotNil(result)
        let changed = try XCTUnwrap(model.rootProject.mediaItem(item.id))
        XCTAssertNotEqual(changed.audioStreams, expected)
        XCTAssertEqual(model.library.entry(item.id)?.asset.url.lastPathComponent, changed.fileName)

        // Resume an earlier scan after the replacement is already open under the same media ID.
        await model.fillAudioStreams(for: pending)
        XCTAssertEqual(model.rootProject.mediaItem(item.id), changed)
        model.undo()
        XCTAssertEqual(model.rootProject.mediaItem(item.id)?.audioStreams, expected)
        model.redo()
        XCTAssertEqual(model.rootProject.mediaItem(item.id), changed)
    }

    @MainActor
    func testTwoEditorsPrepareBothReverseStreamsBeforeLegacyMetadataDiscovery() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Legacy game")
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let source = try await gameRecording()
        var item = try await library.importFile(at: source)
        let ids = try XCTUnwrap(item.audioStreams).map(\.trackID)
        let old = ReversedMedia.urls(for: item, mediaFolder: library.folder).audio
        try FileManager.default.createDirectory(at: old.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("Unverified index-only CAF".utf8).write(to: old)
        item.audioStreams = nil
        project.media.append(item)
        let track = try XCTUnwrap(project.videoTracks.first)
        let clip = try project.insert(media: item.id, inTrack: track.id, at: .zero)
        _ = try project.setReversed(clip.id, true)
        // Separate libraries, like the editor and a queued export. Neither can rely on
        // the inspector having populated legacy stream metadata before playback.
        let first = EditorModel(project: project, store: store, exportOnly: true)
        let second = EditorModel(project: project, store: store, exportOnly: true)
        defer { first.release(); second.release() }
        async let opening: Void = first.open()
        await second.open()
        await opening
        for editor in [first, second] {
            await editor.waitForReversedMedia()
            let copy = try XCTUnwrap(editor.library.reversed.entry(item.id))
            XCTAssertNotNil(copy.video)
            XCTAssertEqual(copy.sourceTrackIDs, ids)
            XCTAssertFalse(copy.assets.contains { $0.url == old })
            XCTAssertNotNil(copy.audio(stream: 0))
            XCTAssertNotNil(copy.audio(stream: 1))
        }
    }

    func testImportNotesEverySoundTrack() async throws {
        let (_, library, item) = try await importGame()
        XCTAssertEqual(item.kind, .video)
        XCTAssertTrue(item.hasAudio)
        let streams = try XCTUnwrap(item.audioStreams)
        XCTAssertEqual(streams.map(\.index), [0, 1])
        XCTAssertEqual(streams.map(\.channels), [1, 1])
        XCTAssertTrue(streams.allSatisfy { $0.duration > Time(seconds: 1.5) })
        XCTAssertNotEqual(streams[0].trackID, streams[1].trackID)
        // Track names, where AVFoundation hands them back.
        if let name = streams[1].name { XCTAssertEqual(name, "Mic") }
        if streams[1].name == "Mic" { XCTAssertEqual(item.likelyVoiceStreams, [1]) }

        let entry = try XCTUnwrap(library.entry(item.id))
        XCTAssertEqual(entry.streams.count, 2)
        XCTAssertEqual(entry.audio(stream: 1).map { Int($0.trackID) }, streams[1].trackID)
        XCTAssertNil(entry.audio(stream: 2))
    }

    func testTrimmedExchangeZipKeepsBothAudioTracksInLegacyRecording() async throws {
        var (project, _, item) = try await importGame()
        let clip = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        try project.trimStart(clip.id, to: Time(seconds: 0.5))
        try project.trimEnd(clip.id, to: Time(seconds: 1.5))
        project.media[0].audioStreams = nil
        let result = try await OtherEditorExporter.export(project, mediaFolder: root.appendingPathComponent("Media"),
                                                          format: .xmeml, media: .trimmed,
                                                          handle: Time(seconds: 0.1), mediaBaseURL: nil) { _ in }
        let zip = try ZipReader(url: result.url, codec: CompressionZipCodec())
        let media = try XCTUnwrap(zip.entries.first { $0.path.contains("/Media/") })
        let copy = root.appendingPathComponent("exchange.mov")
        try zip.data(media).write(to: copy)
        let exported = AVURLAsset(url: copy)
        let duration = try await exported.load(.duration)
        XCTAssertEqual(duration.seconds, 1.2, accuracy: 0.04, "Must be a cut, not the entire original")
        let audio = try await exported.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audio.count, 2)
        XCTAssertEqual(Set(audio.map(\.trackID)).count, 2)
    }

    func testEachStreamPlaysOnItsOwnTrack() async throws {
        var (project, library, item) = try await importGame()
        let picture = try project.insert(media: item.id, inTrack: project.tracks[0].id, at: .zero)
        let sounds = project.linkedClips(of: picture.id).filter { $0.id != picture.id }
        XCTAssertEqual(sounds.map(\.audioStreamIndex).sorted(), [0, 1])

        let built = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: nil))
        let tracks = built.composition.tracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 2)
        let entry = try XCTUnwrap(library.entry(item.id))
        let sources = Set(tracks.flatMap { $0.segments.filter { !$0.isEmpty }.map(\.sourceTrackID) })
        XCTAssertEqual(sources, Set(entry.streams.map(\.trackID)), "both of the file's sound tracks are heard")
        XCTAssertEqual(built.audioMix.inputParameters.count, 2)

        // Merged: one clip, still both tracks heard.
        var merged = Project(name: "Merged")
        merged.media = project.media
        _ = try merged.insert(media: item.id, inTrack: merged.tracks[0].id, at: .zero, streams: .merged)
        let one = try XCTUnwrap(CompositionBuilder.build(merged, library: library, filler: nil))
        XCTAssertEqual(Set(one.composition.tracks(withMediaType: .audio).flatMap { $0.segments.map(\.sourceTrackID) }),
                       Set(entry.streams.map(\.trackID)))

        // Only the second stream: one track, the microphone's.
        let first = try XCTUnwrap(sounds.first { $0.audioStreamIndex == 0 })
        try project.unlink(first.id)
        try project.remove(first.id)
        let alone = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: nil))
        XCTAssertEqual(alone.composition.tracks(withMediaType: .audio).flatMap { $0.segments.map(\.sourceTrackID) },
                       [entry.streams[1].trackID])
    }

    @MainActor
    func testAlreadyCensoredRecordingCannotLeakThroughSwappedSiblingTrack() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var original = try store.create(name: "Protected speech")
        let model = EditorModel(project: original, store: store)
        defer { model.close() }
        let library = model.library
        let recording = try await gameRecording()
        let item = try await library.importFile(at: recording, name: "Match")
        let tone = root.appendingPathComponent("Other.m4a")
        try SampleMedia.makeTone(at: tone, seconds: 1)
        let other = try await library.importFile(at: tone)
        original.media.append(contentsOf: [item, other])
        let entry = try XCTUnwrap(library.entry(item.id))
        XCTAssertEqual(entry.audioTracks.count, 2)
        var swapped = entry
        swapped.audioTracks.reverse()
        let word = TranscriptWord(text: "secret", start: Time(seconds: 1), duration: Time(seconds: 0.3))
        let files = [item.id: Transcript(mediaID: item.id, locale: "en", words: [word])]
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let mic = [item.id: [1]]
        for layout in [AudioStreamLayout.separate, .merged] {
            var project = original
            let picture = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero, streams: layout)
            let later = try project.insert(media: other.id, inTrack: project.audioTracks[0].id, at: picture.range.end)
            let hit = try XCTUnwrap(project.censorHits(files, cleanup: cleanup, sourceStreams: mic).first)
            try project.autoCensor(files, choices: [hit.id: .bleep], cleanup: cleanup, pitch: 880,
                                   level: 0.35, sourceStreams: mic)
            library.install(entry, for: item.id)
            try model.validateExportSources(project, range: picture.range, video: true, audio: true)
            let good = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: nil))
            XCTAssertEqual(good.composition.tracks(withMediaType: .audio).count, 2)

            library.install(swapped, for: item.id)
            let built = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: nil))
            XCTAssertFalse(built.composition.tracks(withMediaType: .video).isEmpty)
            let heard = built.composition.tracks(withMediaType: .audio).flatMap { $0.segments.filter { !$0.isEmpty } }
            XCTAssertEqual(heard.map { $0.sourceURL?.lastPathComponent }, [other.fileName])
            try model.validateExportSources(project, range: picture.range, video: true, audio: false)
            try model.validateExportSources(project, range: later.range, video: false, audio: true)
            // Test the sibling alone. A check restricted to the muted mic would miss the leak.
            if layout == .separate {
                let micTrack = try XCTUnwrap(project.audioTracks.first { $0.clips.first?.audioStreamIndex == 1 })
                try project.setTrackMuted(micTrack.id, true)
            }
            for video in [false, true] {
                XCTAssertThrowsError(try model.validateExportSources(project, range: word.range, video: video, audio: true)) {
                    XCTAssertTrue($0.localizedDescription.contains("censored"), $0.localizedDescription)
                }
            }
        }
    }

    @MainActor
    func testChoosingAnOccupiedStreamSwapsLanesAndUndoRestoresPlayback() async throws {
        var (project, library, item) = try await importGame()
        let picture = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        let model = EditorModel(project: project, store: ProjectStore(root: root))
        defer { model.close() }
        let top = project.audioTracks[0].clips[0]
        let mic = project.audioTracks[1].clips[0]
        model.select(picture.id)
        XCTAssertTrue(model.setAudioStream(1, clipID: top.id))
        XCTAssertEqual(model.audioStream(of: picture.id), 1)
        XCTAssertEqual(model.audioStream(of: mic.id), 0)
        let entry = try XCTUnwrap(library.entry(item.id))
        var isolated = model.project
        try isolated.setTrackMuted(project.audioTracks[1].id, true)
        let playback = try XCTUnwrap(CompositionBuilder.build(isolated, library: library, filler: nil))
        let actual = playback.composition.tracks(withMediaType: .audio)
            .flatMap { $0.segments.filter { !$0.isEmpty }.map(\.sourceTrackID) }
        XCTAssertEqual(actual, [entry.streams[1].trackID])
        XCTAssertFalse(model.setAudioStream(Clip.allAudioStreams, clipID: top.id))
        model.undo()
        XCTAssertEqual(model.project, project)
        XCTAssertTrue(model.edit("Legacy stream assignments") { p in
            try p.setAudioStream(top.id, to: 1)
        })
        XCTAssertTrue(model.separateAudioStreams(clipID: picture.id))
        XCTAssertEqual(model.project.audioTracks.flatMap(\.clips).map(\.audioStreamIndex).sorted(), [0, 1])
        model.undo()
        model.undo()
        XCTAssertTrue(model.edit("Lock sibling") { p in
            let index = try XCTUnwrap(p.tracks.firstIndex { $0.id == project.audioTracks[1].id })
            p.tracks[index].locked = true
        })
        let locked = model.project
        XCTAssertFalse(model.setAudioStream(1, clipID: top.id))
        XCTAssertEqual(model.project, locked)
    }

    @MainActor
    func testBulkMergeKeepsSelectionAndSeparatesOncePerLinkedGroup() async throws {
        var (project, _, item) = try await importGame()
        let track = project.videoTracks[0].id
        let first = try project.insert(media: item.id, inTrack: track, at: .zero)
        let second = try project.insert(media: item.id, inTrack: track, at: first.end)
        let model = EditorModel(project: project, store: ProjectStore(root: root))
        defer { model.close() }
        model.select([project.audioTracks[1].clips[0].id, second.id])
        XCTAssertEqual(model.selectedMultistreamClips.count, 2)
        XCTAssertTrue(model.changeStreamLayout(.merged, clips: model.selectedIDs))
        XCTAssertEqual(model.selection, project.audioTracks[0].clips[0].id)
        XCTAssertEqual(model.selectedMultistreamClips.count, 2)
        let merged = model.project
        XCTAssertEqual(merged.audioTracks.flatMap(\.clips).count, 2)
        XCTAssertTrue(merged.audioTracks.flatMap(\.clips).allSatisfy(\.playsAllAudioStreams))
        XCTAssertTrue(model.changeStreamLayout(.separate, clips: model.selectedMultistreamClips))
        XCTAssertEqual(model.project.audioTracks.flatMap(\.clips).count, 4)
        XCTAssertEqual(model.project.problems(), [])
        model.undo()
        XCTAssertEqual(model.project, merged)
        model.undo()
        XCTAssertEqual(model.project, project)
    }

    func testDifferentSampleRatesPreserveTheMicrophone() throws {
        var music = WaveformBuilder(sampleRate: 44_100, channels: 1)
        music.append([Float](repeating: 0, count: 44_100))
        var mic = WaveformBuilder(sampleRate: 48_000, channels: 1)
        mic.append([Float](repeating: 0, count: 24_000))
        mic.append([Float](repeating: 0.9, count: 24_000))
        let outline = try XCTUnwrap(WaveformCache.outline([music.finish(), mic.finish()]))
        let samples = outline.peaks(in: TimeRange(start: .zero, duration: Time(seconds: 1)), count: 10)
        XCTAssertEqual(samples.high[1], 0)
        XCTAssertGreaterThan(samples.high[8], 0.85)
    }

    @MainActor
    func testOptimisedCopyKeepsMicAfterTheLastPictureWithoutAddingFrames() async throws {
        let source = try await gameRecording(micSeconds: 4)
        let library = MediaLibrary(folder: root.appendingPathComponent("Media", isDirectory: true))
        let item = try await library.importFile(at: source)
        let original = try XCTUnwrap(library.entry(item.id))
        let before = await MediaOptimizer.audioRanges(original.streams)
        let ranges = try XCTUnwrap(before)
        XCTAssertGreaterThan(try XCTUnwrap(ranges.last).end, Time(seconds: 3.9))
        let manager = MediaManager(library: library, projectFolder: root)
        let result = await manager.makeOptimized(item)
        let made = try XCTUnwrap(result)
        var optimized = item
        optimized.fileName = made.fileName
        optimized.audioStreams = made.streams
        let copy = await library.prepare(optimized)
        let after = await MediaOptimizer.audioRanges(copy.streams)
        XCTAssertTrue(MediaOptimizer.matchesTiming(ranges, output: try XCTUnwrap(after)))
        let video = try XCTUnwrap(copy.video)
        let times = try XCTUnwrap(MediaOptimizer.frameTimes(asset: copy.asset, track: video, limit: nil))
        let last = try XCTUnwrap(times.last)
        XCTAssertGreaterThan(last, Time(seconds: 1.9))
        XCTAssertLessThan(last, Time(seconds: 2.1))
    }

    @MainActor
    func testOptimisedCopyKeepsEverySoundTrack() async throws {
        let (_, library, item) = try await importGame()
        let entry = try XCTUnwrap(library.entry(item.id))
        let manager = MediaManager(library: library, projectFolder: root)
        var swapped = entry
        swapped.audioTracks.reverse()
        library.install(swapped, for: item.id)
        let rejected = await manager.makeOptimized(item)
        XCTAssertNil(rejected)
        XCTAssertTrue(manager.optimizationTrackMismatch(item.id))

        library.install(entry, for: item.id)
        let result = await manager.makeOptimized(item)
        let made = try XCTUnwrap(result)
        XCTAssertFalse(manager.optimizationTrackMismatch(item.id))
        var optimized = item
        optimized.fileName = made.fileName
        optimized.audioStreams = made.streams
        let reopened = await library.prepare(optimized)
        XCTAssertEqual(reopened.streams.count, 2)
        XCTAssertTrue(reopened.matchesCensorTracks(of: optimized))
        XCTAssertEqual(made.streams.map(\.name), item.audioStreams?.map(\.name))
        let output = await MediaLibrary.audioStreams(of: reopened.streams)
        XCTAssertEqual(output.compactMap(\.name), MediaOptimizer.trackNames(made.streams))
    }

    func testCaptionListeningBuildsTheVoiceOnly() async throws {
        var (project, library, item) = try await importGame()
        // Named as a recorder would: game in stereo, microphone on its own (the names are what count here).
        let m = try XCTUnwrap(project.media.firstIndex { $0.id == item.id })
        project.media[m].audioStreams?[0].name = "Game"
        project.media[m].audioStreams?[1].name = "Mic"
        _ = try project.insert(media: item.id, inTrack: project.tracks[0].id, at: .zero)
        let listening = project.captionListening(.automatic)
        let built = try XCTUnwrap(CompositionBuilder.build(listening, library: library, filler: nil))
        let entry = try XCTUnwrap(library.entry(item.id))
        XCTAssertEqual(built.composition.tracks(withMediaType: .audio).flatMap { $0.segments.map(\.sourceTrackID) },
                       [entry.streams[1].trackID], "only the microphone")
    }

    @MainActor
    func testWaveformPerStream() async throws {
        let (_, library, item) = try await importGame()
        let cache = WaveformCache(library: library, folder: root.appendingPathComponent("Waveforms"))
        func wave(_ stream: Int) async -> Waveform? {
            await withCheckedContinuation { done in
                if let ready = cache.waveform(for: item, stream: stream, completion: { done.resume(returning: $0) }) {
                    done.resume(returning: ready)
                }
            }
        }
        let first = await wave(0), second = await wave(1)
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
        var all = Clip(mediaID: item.id, start: .zero, duration: Time(seconds: 2))
        all.audioStream = Clip.allAudioStreams
        let both: Waveform? = await withCheckedContinuation { done in
            if let ready = cache.waveform(for: all, of: item, completion: { done.resume(returning: $0) }) {
                done.resume(returning: ready)
            }
        }
        let incomplete: Waveform? = await withCheckedContinuation { done in
            if let ready = cache.waveform(for: item, streams: [0, 7], completion: { done.resume(returning: $0) }) {
                done.resume(returning: ready)
            }
        }
        XCTAssertNil(incomplete)
        XCTAssertNotNil(both)
        XCTAssertEqual(both, Waveform.combined([first, second].compactMap { $0 }))
        XCTAssertEqual(cache.waveform(for: item, streams: [0]) { _ in XCTFail() }, first)
        XCTAssertEqual(cache.waveform(for: item, streams: [1]) { _ in XCTFail() }, second)
        XCTAssertEqual(cache.waveform(for: item, streams: [0, 1]) { _ in XCTFail() }, both)
        XCTAssertEqual(cache.waveform(for: item, streams: [1, 0, 1]) { _ in XCTFail() }, both)
        var stale = item
        stale.fileName = "replacement.mov"
        XCTAssertNil(cache.waveform(for: stale, stream: 0) { result in XCTAssertNil(result) })

        // A replacement with one audio track shares the media ID. Until Undo reopens
        // the two-track source, the replacement must not select the first cached strip.
        let original = try XCTUnwrap(library.entry(item.id))
        let replacement = MediaLibrary.Loaded(asset: AVURLAsset(url: library.url(stale)), video: nil,
                                              audio: original.audio, naturalSize: .zero,
                                              preferredTransform: .identity, length: original.length)
        library.install(replacement, for: item.id)
        XCTAssertEqual(cache.waveform(for: all, of: item) { _ in XCTFail() }, both)

        var received: [Waveform] = []
        let wait = cache.timelineWaveform(for: all, of: item) { wave in
            if let wave { received.append(wave) }
        }
        let recycled = cache.timelineWaveform(for: all, of: item) { _ in XCTFail("Recycled clip received peaks") }
        recycled?.cancel()
        XCTAssertNotNil(wait)
        cache.sourceReopened(stale)
        XCTAssertTrue(received.isEmpty)
        library.install(original, for: item.id)
        cache.sourceReopened(item)
        cache.sourceReopened(item)
        XCTAssertEqual(received, [try XCTUnwrap(both)])
        wait?.cancel()

        // Splitting after the merge restores exactly the selected microphone, even if muted.
        var mic = all
        mic.audioStream = 1
        mic.muted = true
        var strip: Waveform?
        XCTAssertNil(cache.timelineWaveform(for: mic, of: item) { strip = $0 })
        XCTAssertEqual(strip, second)
    }
}
