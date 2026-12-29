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
    /// track by default. A test can substitute a timed microphone signal via micSource.
    private func gameRecording(micSeconds: Double = 2, micSource: URL? = nil) async throws -> URL {
        let video = root.appendingPathComponent("picture.mov")
        let game = root.appendingPathComponent("game.m4a"), mic = micSource ?? root.appendingPathComponent("mic.m4a")
        try await SampleMedia.makeVideo(at: video, width: 160, height: 90, seconds: 2, color: SampleMedia.demoRed)
        try SampleMedia.makeTone(at: game, seconds: 2, frequency: 440)
        if micSource == nil { try SampleMedia.makeTone(at: mic, seconds: micSeconds, frequency: 1000) }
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
        let revision = try XCTUnwrap(library.entry(item.id)?.fileIdentity)
        let old = MediaDerivativeKey.reversed(item, revision: revision, mediaFolder: library.folder).audio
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

    @MainActor
    func testFirstBatchHonoursTargetLaneAndSkipsLockedSoundTracks() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "New sequence")
        let overlay = project.addTrack(.video)
        let first = try XCTUnwrap(project.audioTracks.first?.id)
        let locked = project.addTrack(.audio)
        project.tracks[try XCTUnwrap(project.tracks.firstIndex { $0.id == locked })].locked = true
        try store.save(project)
        let model = try EditorModel(opening: project, store: store)
        defer {
            store.thumbnailer.cancel(project.id)
            model.release()
            model.versionKeeper.flush()
        }
        let photo = root.appendingPathComponent("Intro.png")
        let movie = try await gameRecording()
        let voice = root.appendingPathComponent("Outro.m4a")
        try SampleMedia.makeImage(at: photo, width: 160, height: 90, color: SampleMedia.demoBlue)
        try SampleMedia.makeTone(at: voice, seconds: 1)
        var batch: [MediaLibrary.Staged] = []
        for url in [photo, movie, voice] { batch.append(try await model.library.stageImport(at: url)) }
        await model.commitImports(batch, at: .zero, track: overlay)

        let saved = try ProjectStore(root: store.root).open(project.id)
        XCTAssertEqual(saved.media.map(\.id), batch.map { $0.item.id })
        XCTAssertEqual(saved.videoTracks.first?.clips, [])
        let clips = try XCTUnwrap(saved.track(overlay)?.clips)
        XCTAssertEqual(clips.map(\.mediaID), [batch[0].item.id, batch[1].item.id])
        let picture = try XCTUnwrap(clips.last)
        XCTAssertEqual(picture.start, clips.first?.end)
        XCTAssertEqual(saved.track(locked)?.clips, [])
        let linked = saved.linkedClips(of: picture.id)
        XCTAssertEqual(linked.dropFirst().map(\.audioStreamIndex), [0, 1])
        XCTAssertTrue(linked.allSatisfy { $0.range == picture.range })
        // Leave the silent intro alone, even though the last recording fits in it.
        let outro = try XCTUnwrap(saved.track(first)?.clips.last)
        XCTAssertEqual(outro.mediaID, batch[2].item.id)
        XCTAssertEqual(outro.start, picture.end)
        XCTAssertTrue(saved.problems().isEmpty)
        model.undo()
        XCTAssertEqual(model.rootProject, project)
        XCTAssertFalse(model.canUndo)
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

    @MainActor
    func testLiveAndQueuedExportsRejectReorderedEmbeddedTracksWithTheSameCount() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Queued match")
        let model = EditorModel(project: project, store: store, exportOnly: true)
        defer { model.release() }
        let source = try await gameRecording()
        let item = try await model.library.importFile(at: source)
        project.media = [item]
        let track = try XCTUnwrap(project.videoTracks.first)
        let clip = try project.insert(media: item.id, inTrack: track.id, at: .zero, streams: .separate)
        var queue = ExportQueue()
        queue.add(try ExportQueueItem(project: project, settings: ExportSettings(), title: "Game and mic"))
        let saved = try ExportQueue.decode(ExportQueue.encode(queue))
        let snapshot = try XCTUnwrap(saved.items.first?.snapshot)
        let entry = try XCTUnwrap(model.library.entry(item.id))
        XCTAssertEqual(entry.streams.count, 2)
        XCTAssertNoThrow(try model.validateExportSources(snapshot, range: clip.range, video: true, audio: true))

        var changed = entry
        changed.audioTracks.reverse()
        model.library.install(changed, for: item.id)
        XCTAssertThrowsError(try model.validateExportSources(snapshot, range: clip.range, video: true, audio: true))
        XCTAssertNoThrow(try model.validateExportSources(snapshot, range: clip.range, video: true, audio: false))

        let live = EditorModel(project: project, store: store)
        defer { live.release() }
        live.library.install(changed, for: item.id)
        for video in [true, false] {
            XCTAssertThrowsError(try live.validateExportSources(project, range: clip.range, video: video, audio: true))
        }
        var silent = project
        for track in silent.audioTracks { try silent.setTrackMuted(track.id, true) }
        XCTAssertNoThrow(try live.validateExportSources(silent, range: clip.range, video: true, audio: true))

        // Old snapshots without track IDs still use the original index rules.
        var legacy = snapshot
        legacy.media[0].audioStreams = nil
        XCTAssertNoThrow(try model.validateExportSources(legacy, range: clip.range, video: true, audio: true))
        XCTAssertNoThrow(try live.validateExportSources(legacy, range: clip.range, video: true, audio: true))
        legacy.media[0].audioStreams = [.init(index: 0), .init(index: 1)]
        XCTAssertNoThrow(try model.validateExportSources(legacy, range: clip.range, video: true, audio: true))
        XCTAssertNoThrow(try live.validateExportSources(legacy, range: clip.range, video: true, audio: true))
        changed.audioTracks.removeLast()
        model.library.install(changed, for: item.id)
        XCTAssertThrowsError(try model.validateExportSources(legacy, range: clip.range, video: true, audio: true))
    }

    @MainActor
    func testEditCannotReuseForeignItemOrWrongMicrophoneInSameFile() async throws {
        var (project, library, item) = try await importGame()
        let picture = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        let sound = try project.mergeAudioStreams(picture.id)
        try project.setAudioStream(sound.id, to: 0)
        let game = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: nil))
        let engine = PlayerEngine()
        engine.load(game)
        let foreign = AVPlayerItem(asset: game.composition)
        engine.player.replaceCurrentItem(with: foreign)
        engine.load(game, allowingReuse: true)
        let loaded = try XCTUnwrap(engine.player.currentItem)
        XCTAssertFalse(foreign === loaded)
        try project.setAudioStream(sound.id, to: 1)
        let mic = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: nil))
        XCTAssertEqual(mic.duration, game.duration)
        engine.load(mic, allowingReuse: true)
        let replacement = try XCTUnwrap(engine.player.currentItem)
        XCTAssertFalse(loaded === replacement)
        let composition = try XCTUnwrap(replacement.asset as? AVComposition)
        let streams = composition.tracks(withMediaType: .audio)
            .flatMap { $0.segments.filter { !$0.isEmpty }.map(\.sourceTrackID) }
        let entry = try XCTUnwrap(library.entry(item.id))
        XCTAssertEqual(streams, [entry.streams[1].trackID])
    }

    @MainActor
    func testMicFaderPreservesPictureAndSeekButRouteAndGradeChangesRefresh() async throws {
        var (project, library, item) = try await importGame()
        project.settings.frameRate = .fps30
        let picture = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        // Stop within both encoded tracks, independent of AAC trailing padding.
        try project.trimEnd(picture.id, to: Time(seconds: 1))
        let sound = try XCTUnwrap(project.audioTracks.first { $0.clips.first?.audioStreamIndex == 1 })
        let mic = try XCTUnwrap(sound.clips.first)
        let opened = await SampleMedia.filler()
        let filler = try XCTUnwrap(opened)
        func build(_ p: Project, _ pipeline: ColorPipeline = .sdr) throws -> BuiltTimeline {
            try XCTUnwrap(CompositionBuilder.build(p, library: library, filler: filler,
                                                   media: .originals(library), color: pipeline))
        }
        let built = try build(project)
        XCTAssertEqual(built.composition.tracks(withMediaType: .video).count, 1)
        XCTAssertEqual(built.composition.tracks(withMediaType: .audio).count, 2)
        XCTAssertEqual(Time(built.composition.duration), project.duration)
        let engine = PlayerEngine(previewQuality: .half)
        defer { engine.load(nil) }
        engine.load(built)
        let original = try XCTUnwrap(engine.player.currentItem)
        let originalMix = try XCTUnwrap(original.audioMix)
        var redraws = 0
        engine.scopeDrawingChanged = { redraws += 1 }
        let target = Time(seconds: 0.7)
        engine.scrub(to: Time(seconds: 0.2))
        engine.seek(to: target)
        for gain in [0.85, 0.55, 0.1, 0.95] {
            try project.adjust(mic.id) { $0.volume = gain }
            XCTAssertTrue(engine.update(try build(project)))
            XCTAssertTrue(engine.player.currentItem === original)
            XCTAssertEqual(engine.time, target)
            XCTAssertEqual(original.audioMix?.inputParameters.count, 2)
        }
        XCTAssertFalse(original.audioMix === originalMix)
        XCTAssertEqual(redraws, 0)
        XCTAssertTrue(engine.update(try build(project, .sdrToneMapped)))
        XCTAssertEqual(redraws, 1)
        try project.adjust(picture.id) { $0.color.exposure = 0.25 }
        XCTAssertTrue(engine.update(try build(project, .sdrToneMapped)))
        XCTAssertEqual(redraws, 2)

        // One continuous video, including an active animated glow, can
        // keep playing while a mic fader or a bypassed effect is edited.
        var stacked = project
        let glow = try stacked.addEffect(.radiantGlow, to: picture.id)
        let bypassed = try stacked.addEffect(.radiantGlow, to: picture.id)
        try stacked.setEffectEnabled(bypassed.id, in: picture.id, false)
        try stacked.setKeyframing(true, parameter: "exposure", of: glow.id, in: picture.id, at: .zero)
        let later = Time(seconds: 0.9)
        try stacked.setEffectParameter("exposure", of: glow.id, in: picture.id, to: 1, at: later)
        XCTAssertTrue(engine.update(try build(stacked, .sdrToneMapped)))
        XCTAssertEqual(redraws, 3)
        for gain in [0.1, 0.4, 0.75] {
            try stacked.adjust(mic.id) { $0.volume = gain }
            try stacked.setEffectParameter("threshold", of: bypassed.id, in: picture.id, to: gain, at: nil)
            XCTAssertTrue(engine.update(try build(stacked, .sdrToneMapped)))
            XCTAssertEqual(redraws, 3)
            XCTAssertTrue(engine.player.currentItem === original)
            XCTAssertEqual(engine.time, target)
        }
        // Keys away from the paused frame matter to future playback.
        try stacked.setEffectParameter("exposure", of: glow.id, in: picture.id, to: 2, at: later)
        XCTAssertTrue(engine.update(try build(stacked, .sdrToneMapped)))
        XCTAssertEqual(redraws, 4)
        try stacked.setEffectEnabled(bypassed.id, in: picture.id, true)
        XCTAssertTrue(engine.update(try build(stacked, .sdrToneMapped)))
        XCTAssertEqual(redraws, 5)

        try project.setTrackMuted(sound.id, true)
        let muted = try build(project)
        XCTAssertFalse(engine.update(muted))
        engine.load(muted)
        XCTAssertEqual(engine.player.currentItem?.audioMix?.inputParameters.count, 1)
        XCTAssertEqual(engine.time, target)
        XCTAssertEqual(muted.composition.tracks(withMediaType: .video).count, 1)

        try project.trimStart(picture.id, to: Time(seconds: 0.5))
        let gap = try build(project)
        XCTAssertEqual(gap.composition.tracks(withMediaType: .video).count, 2)
        XCTAssertEqual(Time(gap.composition.duration), project.duration)
        let blank = try XCTUnwrap(gap.videoComposition.instructions.first as? FrameInstruction)
        XCTAssertTrue(blank.layers.isEmpty)
        XCTAssertEqual(blank.requiredSourceTrackIDs?.count, 1)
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
            try model.store.recordingReviews(project.id).rememberNew(
                [.init(item, .audio): try XCTUnwrap(entry.fileIdentity)], in: library.folder)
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
    func testOptimizationRejectsAReplacedSourceWithIdenticalTrackIDs() async throws {
        let (_, library, item) = try await importGame()
        let url = library.url(item)
        let bytes = try Data(contentsOf: url)
        let original = try XCTUnwrap(library.entry(item.id)?.fileIdentity)
        try bytes.write(to: url, options: .atomic)
        XCTAssertNotEqual(original, MediaFileIdentity.readOnWorker(url))
        let manager = MediaManager(library: library, projectFolder: root)
        let before = try FileManager.default.contentsOfDirectory(atPath: library.folder.path).sorted()
        let rejected = await manager.makeOptimized(item)
        XCTAssertNil(rejected)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: library.folder.path).sorted(), before)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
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

    @MainActor
    func testCaptionListeningCompositionExcludesUnchosenNestedMicrophones() async throws {
        let (initial, library, match) = try await importGame()
        var project = initial
        let file = root.appendingPathComponent("interviewer.m4a")
        try SampleMedia.makeTone(at: file, seconds: 2, frequency: 660)
        let interviewer = try await library.importFile(at: file)
        project.media.append(interviewer)
        await library.open(project.media)
        let picture = try project.insert(media: match.id, inTrack: project.videoTracks[0].id, at: .zero,
                                         streams: .separate)
        _ = try project.nest(clipIDs: [picture.id])
        let game = try XCTUnwrap(project.nested[0].tracks.firstIndex { $0.kind == .audio && $0.clips.first?.audioStreamIndex == 0 })
        project.nested[0].tracks[game].muted = true
        let host = try XCTUnwrap(project.transcribedClips().first?.trackID)
        let other = project.addTrack(.audio)
        try project.insert(media: interviewer.id, inTrack: other, at: .zero)
        for (track, item, stream) in [(host, match, 1), (other, interviewer, 0)] {
            let listening = CaptionInputs.speechMix(project.captionListening(.tracks([track])))
            let pinned = try CaptionAudioGuard(project, library: library).capture(listening)
            let built = try XCTUnwrap(CompositionBuilder.build(listening, library: library, filler: nil,
                                                                exportAudio: pinned))
            let segments = built.composition.tracks(withMediaType: .audio).flatMap(\.segments).filter { !$0.isEmpty }
            let entry = try XCTUnwrap(library.entry(item.id))
            XCTAssertEqual(segments.map(\.sourceTrackID), [entry.streams[stream].trackID])
            XCTAssertEqual(segments.compactMap { $0.sourceURL?.lastPathComponent }, [item.fileName])
        }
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
    func testRecycledWaveformSlicesDetachWhileTheSharedReadIsPending() async throws {
        let (_, library, item) = try await importGame()
        let cache = WaveformCache(library: library, folder: root.appendingPathComponent("Waveforms"))
        var clip = Clip(mediaID: item.id, start: .zero, duration: Time(seconds: 2))
        clip.audioStream = Clip.allAudioStreams
        let delivered = expectation(description: "Only mounted slices receive the mix")
        delivered.expectedFulfillmentCount = 2
        var results: [Waveform] = []
        let first = try XCTUnwrap(cache.timelineWaveform(for: clip, of: item) { wave in
            if let wave { results.append(wave) }
            delivered.fulfill()
        })
        // No suspension: even if the decoder finishes on another queue, the
        // callbacks cannot run on the main actor until these views recycle.
        for _ in 0..<1_000 {
            let old = try XCTUnwrap(cache.timelineWaveform(for: clip, of: item) { _ in
                XCTFail("A stale slice received a result")
            })
            old.cancel()
        }
        let last = try XCTUnwrap(cache.timelineWaveform(for: clip, of: item) { wave in
            if let wave { results.append(wave) }
            delivered.fulfill()
        })
        defer { first.cancel(); last.cancel() }
        await fulfillment(of: [delivered], timeout: 10)
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results.first, results.last)
        cache.trim()
        // The individual streams are on disk. A fresh request after pressure
        // must still return the exact waveform for this mix.
        let again: Waveform? = await withCheckedContinuation { done in
            if let ready = cache.waveform(for: clip, of: item, completion: { done.resume(returning: $0) }) {
                done.resume(returning: Optional(ready))
            }
        }
        XCTAssertEqual(again, results.first)
    }

    @MainActor
    func testWaveformsFollowReloadedTrackOrderInMemoryAndOnDisk() async throws {
        let (_, library, item) = try await importGame()
        let cache = WaveformCache(library: library, folder: root.appendingPathComponent("Waveforms"))
        func wave(_ stream: Int) async throws -> Waveform {
            let value: Waveform? = await withCheckedContinuation { continuation in
                if let ready = cache.waveform(for: item, stream: stream, completion: { continuation.resume(returning: $0) }) {
                    continuation.resume(returning: ready)
                }
            }
            return try XCTUnwrap(value)
        }
        let game = try await wave(0), mic = try await wave(1)
        XCTAssertNotEqual(game, mic)
        var changed = try XCTUnwrap(library.entry(item.id))
        changed.audioTracks.reverse()
        library.install(changed, for: item.id)
        let warm = try await wave(0)
        XCTAssertEqual(warm, mic)
        cache.trim()
        let cold = try await wave(1)
        XCTAssertEqual(cold, game)
    }

    @MainActor
    func testReplacementWithSameURLAndTrackIDCannotReuseOldPeaks() async throws {
        let file = root.appendingPathComponent("tone.m4a")
        try SampleMedia.makeTone(at: file, seconds: 1)
        let library = MediaLibrary(folder: root.appendingPathComponent("Media", isDirectory: true))
        var item = try await library.importFile(at: file)
        let cache = WaveformCache(library: library, folder: root.appendingPathComponent("Waveforms"))
        func wave(_ item: MediaItem) async throws -> Waveform {
            let value: Waveform? = await withCheckedContinuation { continuation in
                if let ready = cache.waveform(for: item, completion: { continuation.resume(returning: $0) }) {
                    continuation.resume(returning: ready)
                }
            }
            return try XCTUnwrap(value)
        }
        let first = try await wave(item)
        XCTAssertEqual(first.duration.seconds, 1, accuracy: 0.1)
        for length in [2.0, 3.0] {
            if length == 3 { cache.trim() }
            let previous = try XCTUnwrap(library.entry(item.id))
            try SampleMedia.makeTone(at: library.url(item), seconds: length)
            item.duration = Time(seconds: length)
            let reopened = await library.prepare(item)
            XCTAssertEqual(previous.audio?.trackID, reopened.audio?.trackID)
            XCTAssertNotEqual(previous.fileIdentity, reopened.fileIdentity)
            library.install(reopened, for: item.id)
            let next = try await wave(item)
            XCTAssertEqual(next.duration.seconds, length, accuracy: 0.1)
        }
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
        // A pre-stream project can still be learning the restored track list.
        // The loaded recording determines both the mix and the selected mic.
        var legacy = item
        legacy.audioStreams = nil
        XCTAssertEqual(cache.waveform(for: all, of: legacy) { _ in XCTFail() }, both)
        var selected = all
        selected.audioStream = 1
        XCTAssertEqual(cache.waveform(for: selected, of: legacy) { _ in XCTFail() }, second)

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

extension AudioStreamEngineTests {
    @MainActor
    func testUnavailableFirstReverseStreamKeepsSecondMicAtItsIndexAndCanRetry() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Partial reverse")
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let source = try await gameRecording(micSeconds: 1)
        let item = try await library.importFile(at: source)
        project.media = [item]
        let clip = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero, streams: .merged)
        try project.setAudioStream(clip.id, to: 1)
        _ = try project.setReversed(clip.id, true)
        let revision = try XCTUnwrap(library.entry(item.id)?.fileIdentity)
        let base = MediaDerivativeKey.reversed(item, revision: revision, mediaFolder: library.folder).audio
        let gameID = try XCTUnwrap(item.audioStreams?.first?.trackID)
        let blocked = ReversedMedia.audioURL(base, stream: 0, sourceTrackID: gameID)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        let model = EditorModel(project: project, store: store, exportOnly: true)
        defer { model.release() }
        await model.open()
        await model.waitForReversedMedia()
        let partial = try XCTUnwrap(model.library.reversed.entry(item.id))
        XCTAssertNotNil(partial.video)
        XCTAssertNil(partial.audio(stream: 0))
        XCTAssertNotNil(partial.audio(stream: 1))
        let good = try XCTUnwrap(partial.audioFiles[1])
        XCTAssertTrue(ReverseProxyMaker.completeAudio(good.url, length: item.duration))
        try await model.validateExportSources(project, range: clip.range, video: false, audio: true).verify()
        try project.setAudioStream(clip.id, to: 0)
        XCTAssertThrowsError(try model.validateExportSources(project, range: clip.range, video: false, audio: true))
        try FileManager.default.removeItem(at: blocked)
        await model.waitForReversedMedia()
        let complete = try XCTUnwrap(model.library.reversed.entry(item.id))
        XCTAssertNotNil(complete.audio(stream: 0))
        XCTAssertEqual(complete.audioFiles[1]?.revision, good.revision)
        try await model.validateExportSources(project, range: clip.range, video: false, audio: true).verify()
    }

    @MainActor
    func testAnalysisStopsAtLastPictureWhenSecondTrackRunsOver() async throws {
        let movie = try await gameRecording(micSeconds: 2.7)
        let library = MediaLibrary(folder: root.appendingPathComponent("Media", isDirectory: true))
        let item = try await library.importFile(at: movie)
        XCTAssertEqual(item.duration.seconds, 2, accuracy: 0.05)
        let cache = AnalysisAudioCache(library: library)
        let read = await cache.signal(for: item, stream: 1, cancel: AnalysisCancelFlag(), progress: { _ in })
        let signal = try XCTUnwrap(read)
        XCTAssertEqual(signal.duration.seconds, item.duration.seconds, accuracy: 1 / signal.sampleRate)
    }

    @MainActor
    func testRemixUsesTheSongOnTrackTwoAndUndoKeepsTheGameGrid() async throws {
        let url = root.appendingPathComponent("song.m4a")
        try autoreleasepool {
            let song = RemixRequestTests.song()
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1
            ], commonFormat: .pcmFormatFloat32, interleaved: false)
            let count = AVAudioFrameCount(song.samples.count * 4)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count))
            buffer.frameLength = count
            let samples = try XCTUnwrap(buffer.floatChannelData)[0]
            for i in 0..<Int(count) { samples[i] = song.samples[i / 4] }
            try file.write(from: buffer)
        }
        let recording = try await gameRecording(micSource: url)
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var p = try store.create(name: "Session")
        let library = MediaLibrary(folder: store.mediaFolder(p.id))
        var item = try await library.importFile(at: recording)
        item.beats = BeatGrid(bpm: 80, beats: (0..<32).map { Time(seconds: Double($0) * 0.75) })
        p.media.append(item)
        let clip = try p.insert(media: item.id, inTrack: p.audioTracks[0].id, at: .zero, streams: .merged)
        try p.setAudioStream(clip.id, to: 1)
        try store.save(p)
        let model = EditorModel(project: p, store: store)
        defer { model.close() }
        await model.open()
        model.selection = clip.id
        let plan = await model.remixMusic(clipID: clip.id, to: .duration(Time(seconds: 12)))
        XCTAssertEqual(try XCTUnwrap(plan).beat.seconds, 0.5, accuracy: 0.03)
        XCTAssertGreaterThan(model.project.audioTracks[0].clips.count, 1)
        XCTAssertTrue(model.project.audioTracks[0].clips.allSatisfy { $0.audioStreamIndex == 1 })
        XCTAssertEqual(model.project.mediaItem(item.id)?.beats, item.beats)
        model.undo()
        XCTAssertEqual(model.project.audioTracks, p.audioTracks)
    }

    /// A step from 1 kHz to 1.4 kHz halfway through the third word makes
    /// reversal distinguishable from replaying the original or muting it.
    private func steppedMic(at url: URL) throws {
        try autoreleasepool {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1
            ], commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 88_200))
            buffer.frameLength = buffer.frameCapacity
            let samples = try XCTUnwrap(buffer.floatChannelData)[0]
            for i in 0..<Int(buffer.frameLength) {
                let frequency = (52_920..<61_740).contains(i) ? 1400.0 : 1000.0
                samples[i] = Float(0.3 * sin(2 * Double.pi * frequency * Double(i) / 44_100))
            }
            try file.write(from: buffer)
        }
    }

    @MainActor
    private func censoredRecording() async throws -> (ProjectStore, Project, Clip, URL) {
        let mic = root.appendingPathComponent("steps.m4a")
        try steppedMic(at: mic)
        let recording = try await gameRecording(micSource: mic)
        let effect = root.appendingPathComponent("chime.m4a")
        try SampleMedia.makeTone(at: effect, seconds: 0.5, frequency: 1600)
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Audio treatment")
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let item = try await library.importFile(at: recording)
        let chime = try await library.importFile(at: effect)
        project.media.append(contentsOf: [item, chime])
        let picture = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero, streams: .separate)
        let model = EditorModel(project: project, store: store, exportOnly: true)
        defer { model.release() }
        await model.open()
        let words = [
            TranscriptWord(text: "one", start: Time(seconds: 0.3), duration: Time(seconds: 0.25)),
            TranscriptWord(text: "two", start: Time(seconds: 0.65), duration: Time(seconds: 0.1)),
            TranscriptWord(text: "more", start: Time(seconds: 0.75), duration: Time(seconds: 0.15)),
            TranscriptWord(text: "three", start: Time(seconds: 1), duration: Time(seconds: 0.4)),
            TranscriptWord(text: "four", start: Time(seconds: 1.5), duration: Time(seconds: 0.25))
        ]
        let files = [item.id: Transcript(mediaID: item.id, locale: "en", words: words)]
        let routes = [item.id: [1]]
        try model.transcripts.saveDetected(files, streams: routes, chosen: [item.id])
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: words.map(\.text))
        let hits = model.project.censorHits(files, cleanup: cleanup, sourceStreams: routes)
        XCTAssertEqual(hits.map(\.text), words.map(\.text))
        let treatments: [WordCensor.Sound] = [.bleep, .mute, .mute, .reverse, .custom]
        let choices = Dictionary(uniqueKeysWithValues: zip(hits.map(\.id), treatments))
        let custom = try XCTUnwrap(hits.last)
        // Cancel on the same actor before yielding. Even an otherwise valid
        // review must not install a partial edit or create an undo step.
        let reviewed = model.project
        let cancelled = Task { @MainActor in
            await model.autoCensor(choices, cleanup: cleanup, pitch: 800, level: 0.35, blur: false,
                                   custom: [custom.id: chime.id], removing: [], reviewed: reviewed,
                                   reviewedFiles: files, sourceStreams: routes)
        }
        cancelled.cancel()
        let changed = await cancelled.value
        XCTAssertFalse(changed)
        XCTAssertEqual(model.project, reviewed)
        XCTAssertFalse(model.canUndo)
        let applied = await model.autoCensor(choices, cleanup: cleanup, pitch: 800, level: 0.35, blur: false,
                                             custom: [custom.id: chime.id], removing: [], reviewed: model.project,
                                             reviewedFiles: files, sourceStreams: routes)
        try store.recordingReviews(project.id).rememberNew(
            [.init(item, .audio): try XCTUnwrap(model.library.entry(item.id)?.fileIdentity)], in: model.library.folder)
        XCTAssertTrue(applied, model.message ?? "Could not apply audio replacements")
        XCTAssertTrue(model.edit("Trim") { _ = try $0.trimStart(picture.id, to: Time(seconds: 0.1)) })
        return (store, model.project, picture, recording)
    }

    @MainActor
    func testCensorTreatmentsReachTheMeteredMixAndExportAfterStreamEdits() async throws {
        let (store, project, picture, _) = try await censoredRecording()
        let model = EditorModel(project: project, store: store, exportOnly: true)
        defer { model.release() }
        await model.open()
        XCTAssertEqual(model.audioStream(of: picture.id), 0)
        XCTAssertTrue(model.setAudioStream(1, clipID: picture.id))
        XCTAssertEqual(model.audioStream(of: picture.id), 1)
        for state in ["swapped", "merged", "separated", "muted"] {
            if state == "merged" { XCTAssertTrue(model.mergeAudioStreams(clipID: picture.id)) }
            if state == "separated" { XCTAssertTrue(model.separateAudioStreams(clipID: picture.id)) }
            if state == "muted" {
                let mic = try XCTUnwrap(model.project.audioTracks.first { $0.clips.first?.audioStreamIndex == 1 })
                XCTAssertTrue(model.edit("Mute microphone") { try $0.setTrackMuted(mic.id, true) })
            }
            let edit = model.project
            XCTAssertEqual(edit.audioTracks.flatMap(\.clips).count, state == "merged" ? 1 : 2)
            try await renderCensorComparison(edit, model: model, name: state, micMuted: state == "muted")
        }
    }

    @MainActor
    func testReviewedRelinkAndReopenKeepAllTreatmentsAndFadeOnlyAtWordEdges() async throws {
        let (store, project, picture, original) = try await censoredRecording()
        try store.save(project)
        let item = try XCTUnwrap(project.mediaItem(picture.mediaID))
        let folder = store.mediaFolder(project.id)
        try FileManager.default.removeItem(at: folder.appendingPathComponent(item.fileName))
        let editor = EditorModel(project: project, store: store)
        let notes = await editor.relink(mediaID: item.id, to: original) { warnings in
            XCTAssertTrue(warnings.contains { $0.contains("Auto censor") })
            return true
        }
        XCTAssertNotNil(notes, editor.message ?? "Failed to locate original recording")
        XCTAssertNotEqual(editor.rootProject.mediaItem(item.id)?.fileName, item.fileName)
        // This cut must not fade speech back into the middle of the second mute.
        XCTAssertTrue(editor.edit("Cut inside word") { _ = try $0.split(picture.id, at: Time(seconds: 0.8)) })
        XCTAssertTrue(editor.saveNow())
        editor.close()
        editor.release()
        let disk = ProjectStore(root: store.root)
        let reopened = try disk.open(project.id)
        let model = EditorModel(project: reopened, store: disk, exportOnly: true)
        defer { model.release() }
        await model.open()
        try await renderCensorComparison(reopened, model: model, name: "relinked")
        var isolated = reopened
        let game = try XCTUnwrap(isolated.audioTracks.first { $0.clips.first?.audioStreamIndex == 0 })
        try isolated.setTrackMuted(game.id, true)
        try await renderCensorComparison(isolated, model: model, name: "mic", micOnly: true)

        // The visible pictures inside the nest must not play the untreated
        // first stream when their linked audio is on a separate host.
        let ids = isolated.videoTracks.flatMap(\.clips).map(\.id)
        _ = try isolated.nest(clipIDs: ids)
        try await renderCensorComparison(isolated, model: model, name: "nested-mic", micOnly: true)
    }

    @MainActor
    private func renderCensorComparison(_ edit: Project, model: EditorModel, name: String,
                                        micMuted: Bool = false, micOnly: Bool = false) async throws {
        let range = TimeRange(start: Time(seconds: 0.1), end: Time(seconds: 1.9))
        let sources = try model.validateExportSources(edit, range: range, video: false, audio: true)
        // Fresh stateful taps per pass. Render the player's metered mix
        // offline too, so the test never needs speakers or a microphone.
        for preview in [true, false] {
            let built = try XCTUnwrap(CompositionBuilder.build(
                edit, library: model.library, filler: nil,
                media: preview ? MediaResolver.originals(model.library) : nil,
                meters: preview ? AudioMeterBus() : nil, exportAudio: preview ? nil : sources))
            let output = root.appendingPathComponent(name + (preview ? "-preview.wav" : "-export.wav"))
            try await ExportRenderer(ExportFormats.audioRequest(built, .wav, range: range, to: output)).run()
            try verifyCensoredMix(at: output, offset: range.start.seconds, micMuted: micMuted, micOnly: micOnly)
        }
    }

    /// Inspect the samples themselves. A brief click or a single leaked packet can
    /// be almost invisible to a 100 ms spectral probe.
    private func verifyMicEdges(_ samples: UnsafeBufferPointer<Float>, offset: Double, label: String) {
        func index(_ t: Double) -> Int { Int(((t - offset) * 48_000).rounded()) }
        guard index(0.29) >= 0, index(1.76) <= samples.count else { return XCTFail("Incomplete \(label)") }
        // One full 1 kHz cycle per bin. The outer and inner milliseconds of
        // the three-ms fade should have different energy in either direction.
        func rms(_ t: Double) -> Double {
            let start = index(t)
            let energy = samples[start..<(start + 48)].reduce(0.0) { $0 + Double($1) * Double($1) }
            return sqrt(energy / 48)
        }
        for (clean, outer, inner) in [(0.645, 0.650, 0.652), (0.905, 0.899, 0.897)] {
            let reference = rms(clean)
            XCTAssertGreaterThan(reference, 0.05, label)
            XCTAssertEqual(rms(outer) / reference, 0.84, accuracy: 0.18, label)
            XCTAssertEqual(rms(inner) / reference, 0.19, accuracy: 0.13, label)
        }
        let silence = samples[index(0.654)..<index(0.896)]
        XCTAssertLessThan(silence.map { abs($0) }.max() ?? 1, 0.001, label)
        // A click has a large second difference compared with these band-limited tones.
        let limit = Float(rms(0.645) * 0.35)
        for edge in [0.3, 0.55, 0.65, 0.9, 1.0, 1.4, 1.5, 1.75] {
            var largest: Float = 0
            for i in index(edge - 0.005)..<index(edge + 0.005) {
                largest = max(largest, abs(samples[i - 1] - 2 * samples[i] + samples[i + 1]))
            }
            XCTAssertLessThan(largest, limit, "\(label) at \(edge) s")
        }
    }

    private func verifyCensoredMix(at url: URL, offset: Double, micMuted: Bool, micOnly: Bool) throws {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        XCTAssertEqual(file.processingFormat.sampleRate, 48_000)
        XCTAssertEqual(file.processingFormat.channelCount, 2)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 96_000))
        try file.read(into: buffer)
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0..<Int(buffer.format.channelCount) {
            let samples = channels[channel]
            // 100 ms contains an integer number of cycles of every test tone.
            // Use both quadratures so encoder delay and phase cannot hide leaks.
            func amplitude(_ frequency: Double, at start: Double, count: Int = 4800) -> Double {
                let index = Int(((start - offset) * 48_000).rounded())
                guard index >= 0, index + count <= Int(buffer.frameLength) else {
                    XCTFail("Missing samples at \(start) in \(url.lastPathComponent)")
                    return 0
                }
                var real = 0.0, imaginary = 0.0
                for i in 0..<count {
                    let phase = 2 * Double.pi * frequency * Double(i) / 48_000
                    let sample = Double(samples[index + i])
                    real += sample * cos(phase)
                    imaginary += sample * sin(phase)
                }
                return hypot(real, imaginary) * 2 / Double(count)
            }
            let game = amplitude(440, at: 0.15)
            let reference = micOnly ? amplitude(1000, at: 0.15) : game
            XCTAssertGreaterThan(reference, 0.1)
            if micOnly {
                XCTAssertLessThan(game, reference * 0.025)
                verifyMicEdges(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)),
                               offset: offset, label: "\(url.lastPathComponent) channel \(channel)")
            }
            // A 25 ms probe isolates the join of two muted words. Both
            // game and mic still have an exact number of cycles here.
            XCTAssertLessThan(amplitude(1000, at: 0.7375, count: 1200), reference * 0.025, url.lastPathComponent)
            let probes: [(Double, Double?)] = [(0.15, 1000), (0.35, 800), (0.7, nil), (1.05, 1400),
                                               (1.25, 1000), (1.55, 1600), (1.78, 1000)]
            for (time, wanted) in probes {
                let label = "\(url.lastPathComponent), channel \(channel), \(time) s"
                XCTAssertEqual(amplitude(440, at: time), micOnly ? 0 : game, accuracy: reference * (micOnly ? 0.025 : 0.15), label)
                for tone in [800.0, 1000, 1400, 1600] {
                    let strength = amplitude(tone, at: time)
                    // Track mute must silence the replacements as well as untreated speech.
                    if !micMuted && wanted == tone {
                        XCTAssertGreaterThan(strength, reference * 0.08, "Missing \(tone) Hz in \(label)")
                    } else {
                        XCTAssertLessThan(strength, reference * 0.025, "Unexpected \(tone) Hz in \(label)")
                    }
                }
            }
        }
    }
}

extension AudioStreamEngineTests {
    @MainActor
    func testExportUsesTheSelectedReverseMicAndChecksOnlyItsCopy() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Reverse mic")
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let mic = root.appendingPathComponent("steps.m4a")
        try steppedMic(at: mic)
        let recording = try await gameRecording(micSource: mic)
        let item = try await library.importFile(at: recording)
        project.media = [item]
        let lane = project.audioTracks[0].id
        let first = try project.insert(media: item.id, inTrack: lane, at: .zero, streams: .merged)
        let second = try project.insert(media: item.id, inTrack: lane, at: first.range.end, streams: .merged)
        try project.setAudioStream(first.id, to: 0)
        try project.setAudioStream(second.id, to: 1)
        _ = try project.setReversed(second.id, true)
        let model = EditorModel(project: project, store: store, exportOnly: true)
        defer { model.release() }
        await model.open()
        await model.waitForReversedMedia()
        let copy = try XCTUnwrap(model.library.reversed.entry(item.id))
        XCTAssertEqual(copy.audioFiles.count, 2)
        let range = TimeRange(start: .zero, duration: project.duration)
        let mix = try model.validateExportSources(project, range: range, video: false, audio: true)
        let built = try XCTUnwrap(CompositionBuilder.build(project, library: model.library, filler: nil, exportAudio: mix))
        let output = root.appendingPathComponent("two-mics.wav")
        let request = ExportFormats.audioRequest(built, .wav, range: range, to: output)
        XCTAssertEqual(request.audioSources?.inputs.count, 2)

        // The game is heard forwards. Replacing only the unused game CAF is immaterial.
        let gameCopy = try XCTUnwrap(copy.audioFiles[0]).url
        try Data(contentsOf: gameCopy).write(to: gameCopy, options: .atomic)
        try await ExportRenderer(request).run()
        let file = try AVAudioFile(forReading: output, commonFormat: .pcmFormatFloat32, interleaved: false)
        XCTAssertEqual(file.processingFormat.sampleRate, 48_000)
        func amplitude(_ hz: Double, at time: Double) throws -> Double {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4800))
            file.framePosition = AVAudioFramePosition((time * 48_000).rounded())
            try file.read(into: buffer)
            XCTAssertEqual(buffer.frameLength, 4800)
            let data = try XCTUnwrap(buffer.floatChannelData)[0]
            var x = 0.0, y = 0.0
            for i in 0..<Int(buffer.frameLength) {
                let phase = Double(i) * hz * 2 * Double.pi / 48_000
                x += Double(data[i]) * cos(phase)
                y += Double(data[i]) * sin(phase)
            }
            return hypot(x, y) / 2400
        }
        let reversedStep = second.start.seconds + item.duration.seconds - 1.35
        XCTAssertGreaterThan(try amplitude(440, at: 0.3), 0.1)
        // The short 1.4 kHz step is at 1.2–1.4 seconds in the original mic.
        XCTAssertGreaterThan(try amplitude(1400, at: reversedStep), 0.08)
        XCTAssertLessThan(try amplitude(1000, at: reversedStep), 0.02)
        XCTAssertLessThan(try amplitude(440, at: reversedStep), 0.02)

        let micCopy = try XCTUnwrap(copy.audioFiles[1]).url
        try Data(contentsOf: micCopy).write(to: micCopy, options: .atomic)
        do {
            try await mix.verify()
            XCTFail("Replacement of the selected microphone CAF went unnoticed")
        } catch { XCTAssertTrue(error is ExportError) }
        let forwards = try model.validateExportSources(project, range: first.range, video: false, audio: true)
        try await forwards.verify()
        let fresh = await model.library.prepare(item)
        model.library.install(fresh, for: item.id)
        XCTAssertNil(CompositionBuilder.build(project, library: model.library, filler: nil, exportAudio: forwards))
        XCTAssertNotNil(CompositionBuilder.build(project, library: model.library, filler: nil))
    }

    @MainActor
    func testSamePathReplacementDuringRenderDiscardsTheFile() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Interrupted")
        let model = EditorModel(project: project, store: store)
        defer { model.release() }
        let tone = root.appendingPathComponent("mic.m4a")
        try SampleMedia.makeTone(at: tone, seconds: 2)
        let item = try await model.library.importFile(at: tone)
        project.media = [item]
        let clip = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero)
        let sources = try model.validateExportSources(project, range: clip.range, video: false, audio: true)
        let built = try XCTUnwrap(CompositionBuilder.build(project, library: model.library, filler: nil, exportAudio: sources))
        let url = model.library.url(item)
        let bytes = try Data(contentsOf: url)
        let first = try XCTUnwrap(MediaFileIdentity.readOnWorker(url))
        let output = root.appendingPathComponent("partial.wav")
        let renderer = ExportRenderer(ExportFormats.audioRequest(built, .wav, range: clip.range, to: output))
        renderer.onProgress = { fraction in
            if fraction < 1, MediaFileIdentity.readOnWorker(url) == first {
                try? bytes.write(to: url, options: .atomic)
            }
        }
        do {
            try await renderer.run()
            XCTFail("Published a file after its source changed")
        } catch {
            XCTAssertNotEqual(MediaFileIdentity.readOnWorker(url), first)
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
    }

    func testExportRequiresEveryRemapPieceInTheChosenRangeExceptHolds() async throws {
        let url = root.appendingPathComponent("mic.m4a")
        try SampleMedia.makeTone(at: url, seconds: 2)
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let first = TimeRange(start: .zero, duration: Time(seconds: 0.5))
        let missing = TimeRange(start: first.end, duration: first.duration)
        let pieces = [RemapPiece(timeline: first, source: first, hold: false, reversedFile: false),
                      RemapPiece(timeline: missing, source: missing, hold: false, reversedFile: true)]
        func inserted(required: TimeRange?, hold: Bool = false) throws -> Bool {
            let composition = AVMutableComposition()
            let lane = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio,
                                                                  preferredTrackID: kCMPersistentTrackID_Invalid))
            var edited = pieces
            edited[1].hold = hold
            return TimeRemapRenderer.insert(edited, from: track, reversedFrom: nil, into: lane,
                                            video: false, requiredRange: required)
        }
        XCTAssertFalse(try inserted(required: missing))
        XCTAssertTrue(try inserted(required: first))
        XCTAssertTrue(try inserted(required: missing, hold: true))
        XCTAssertTrue(try inserted(required: nil))
    }
}
