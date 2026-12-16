import AVFoundation
import EditorCore
import XCTest
@testable import Editor

final class SpeakerSavedRouteTests: XCTestCase {
    /// Quiet syllables of identical pitch, alternating every half-second.
    /// Only the two independent tracks distinguish the speakers.
    private func writeMic(_ url: URL, rate: Int, turn: Int) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Double(rate),
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32,
                                   interleaved: false)
        let frames = AVAudioFrameCount(4 * rate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<Int(frames) {
            let word = i / (rate / 2)
            let time = Double(i) / Double(rate) - Double(word) / 2
            let phase = 2 * Double.pi * 120 * time
            samples[i] = word % 2 == turn && (0.125..<0.375).contains(time)
                ? Float(0.0034 * sin(phase) + 0.0017 * sin(2 * phase)) : 0
        }
        try file.write(from: buffer)
    }

    private func interview(in root: URL) async throws -> URL {
        let composition = AVMutableComposition()
        for (turn, rate) in [44_100, 16_000].enumerated() {
            let url = root.appendingPathComponent("mic-\(turn).wav")
            try writeMic(url, rate: rate, turn: turn)
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            let source = try XCTUnwrap(tracks.first)
            let target = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio,
                                                                    preferredTrackID: kCMPersistentTrackID_Invalid))
            let range = try await source.load(.timeRange)
            try target.insertTimeRange(range, of: source, at: .zero)
        }
        let result = root.appendingPathComponent("Interview.mov")
        let session = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        session.outputURL = result
        session.outputFileType = .mov
        await session.export()
        XCTAssertEqual(session.status, .completed, String(describing: session.error))
        return result
    }

    @MainActor
    func testSoloAuditionUsesOnePhysicalTrackAndNeverRewritesTheTranscript() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Review")
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let source = try await interview(in: root)
        let item = try await library.importFile(at: source)
        project.media.append(item)
        _ = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero, streams: .merged)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close(); model.versionKeeper.flush() }
        await model.open()
        let word = TranscriptWord(text: "Guest", start: Time(seconds: 0.5), duration: Time(seconds: 0.5), speaker: 0)
        let file = Transcript(mediaID: item.id, locale: "en-US", words: [word], speakers: ["Sam"])
        try model.transcripts.saveDetected([item.id: file], streams: [item.id: [0, 1]], chosen: [item.id])
        let loaded = try XCTUnwrap(model.library.entry(item.id))
        let route = try XCTUnwrap(model.speakerPlaybackTracks(for: item.id))
        XCTAssertEqual(route.choices.count, 2)
        let audition = model.speakerAudition
        for choice in route.choices {
            let plan = try SpeakerPassage(root: model.rootProject, project: model.project, transcript: file,
                                          source: item.id, timeline: [], selection: 0...0, saved: [0, 1],
                                          trackIDs: loaded.streams.map { Int($0.trackID) }, solo: choice)
            let composition = try await SpeakerAudition.audio(plan, from: loaded)
            let tracks = try await composition.load(.tracks)
            XCTAssertEqual(tracks.count, 1)
            let track = try XCTUnwrap(tracks.first as? AVCompositionTrack)
            let segments = track.segments.filter { !$0.isEmpty }
            XCTAssertEqual(segments.map { Int($0.sourceTrackID) }, [choice.stream.trackID])
            audition.start(model: model, source: item.id, timeline: [], selection: 0...0, solo: choice)
            XCTAssertEqual(audition.solo, choice.stream)
        }
        audition.start(model: model, source: item.id, timeline: [], selection: 0...0)
        XCTAssertNil(audition.solo)
        XCTAssertEqual(model.transcripts.transcript(item.id), file)
        XCTAssertEqual(model.transcripts.confirmedMicrophones[item.id], [0, 1])
        XCTAssertFalse(model.canUndo)

        let old = try XCTUnwrap(route.choices.last)
        audition.start(model: model, source: item.id, timeline: [], selection: 0...0, solo: old)
        try model.transcripts.saveDetected([item.id: file], streams: [item.id: [1]], chosen: [item.id])
        XCTAssertEqual(audition.state, .idle)
        XCTAssertNil(audition.solo)
        XCTAssertNil(model.speakerPlaybackTracks(for: item.id))
        audition.start(model: model, source: item.id, timeline: [], selection: 0...0, solo: old)
        XCTAssertEqual(audition.state, .failed(SpeakerPassage.Failure.changed.localizedDescription))
    }

    @MainActor
    func testReplacementWithSameTracksCannotLabelSavedWords() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Two microphones")
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let source = try await interview(in: root)
        let item = try await library.importFile(at: source)
        project.media.append(item)
        _ = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero, streams: .merged)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close(); model.versionKeeper.flush() }
        await model.open()
        let words = (0..<8).map {
            TranscriptWord(text: "Word \($0)", start: Time(seconds: Double($0) / 2), duration: Time(seconds: 0.5))
        }
        let file = Transcript(mediaID: item.id, locale: "en-US", words: words)
        try model.transcripts.saveDetected([item.id: file], streams: [item.id: [0, 1]], chosen: [item.id])
        let loaded = try XCTUnwrap(model.library.entry(item.id))
        try await loaded.requireCurrentSpeechSource()
        // Even an exact copy has a new file identity when Files swaps it in.
        let url = model.library.url(item)
        try Data(contentsOf: url).write(to: url, options: .atomic)
        XCTAssertNotNil(model.library.reviewedAudio(item, streams: [0, 1]))
        let detected = await model.detectTimelineSpeakers(locale: Locale(identifier: file.locale))
        XCTAssertFalse(detected)
        XCTAssertEqual(model.message, SpeakerMicrophones.Failure.changed.errorDescription)
        XCTAssertEqual(model.transcripts.all[item.id], file)
        XCTAssertTrue(model.transcripts.inferredSpeakerWords.isEmpty)
        XCTAssertTrue(model.transcripts.isolatedSpeakers.isEmpty)
        XCTAssertEqual(model.transcripts.confirmedMicrophones[item.id], [0, 1])
    }

    @MainActor
    func testVerifiedMicNamesOnlyTheDetectedGroup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Isolated voices")
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let source = try await interview(in: root)
        let item = try await library.importFile(at: source)
        project.media.append(item)
        _ = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero, streams: .merged)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close(); model.versionKeeper.flush() }
        let words = (0..<8).map { index in
            TranscriptWord(text: "Word \(index)", start: Time(seconds: Double(index) / 2), duration: Time(seconds: 0.5))
        }
        let file = Transcript(mediaID: item.id, locale: "en-US", words: words)
        try model.transcripts.saveDetected([item.id: file], streams: [item.id: [0, 1]], chosen: [item.id])
        let detected = await model.detectTimelineSpeakers(locale: Locale(identifier: file.locale))
        XCTAssertTrue(detected, model.message ?? "Detection failed")
        let before = try XCTUnwrap(model.transcripts.transcript(item.id))
        let offer = try XCTUnwrap(model.transcripts.isolatedSpeakers[item.id]?[0])
        XCTAssertEqual(offer.turns, 4)
        XCTAssertTrue(offer.input.hasPrefix("Track 1"))
        do {
            try await model.nameIsolatedSpeaker(offer, name: "Stale") { false }
            XCTFail("A stale selection must not rename a group")
        } catch SpeakerMicrophones.Failure.changed {}
        try await model.nameIsolatedSpeaker(offer, name: "Kai") { true }
        XCTAssertEqual(model.transcripts.all[item.id]?.speakers, ["Kai", "Speaker 2"])
        XCTAssertEqual(model.transcripts.all[item.id]?.words, before.words)
        let guest = try XCTUnwrap(model.transcripts.isolatedSpeakers[item.id]?[1])
        try await model.nameIsolatedSpeaker(guest, name: "Sam") { true }
        XCTAssertEqual(model.transcripts.all[item.id]?.speakers, ["Kai", "Sam"])
        XCTAssertEqual(model.transcripts.confirmedMicrophones[item.id], [0, 1])
    }

    func testCancelledTailReadCannotUseEvenTheLastSample() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try await interview(in: root)
        let asset = AVURLAsset(url: file)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.last)
        let job = Task {
            var decoded = IndexSet(integersIn: 0..<191_999)
            var pcm = [Float](repeating: 0, count: 192_000)
            withUnsafeCurrentTask { $0?.cancel() }
            XCTAssertThrowsError(try EditorModel.recoverSpeakerTail(asset: asset, track: track,
                range: TimeRange(start: .zero, end: Time(seconds: 4)), pcm: &pcm, decoded: &decoded)) {
                XCTAssertTrue($0 is CancellationError)
            }
            XCTAssertFalse(decoded.contains(191_999))
        }
        await job.value
    }

    func testNativeTrackEndReadRecoversOnlyTheMissingFramesOnBothTracks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try await interview(in: root)
        let asset = AVURLAsset(url: file)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 2)
        for (i, track) in tracks.enumerated() {
            var decoded = IndexSet(integersIn: 0..<180_000)
            var pcm = [Float](repeating: 0, count: 192_000)
            pcm[179_999] = 1
            try EditorModel.recoverSpeakerTail(asset: asset, track: track,
                                               range: TimeRange(start: .zero, end: Time(seconds: 4)),
                                               pcm: &pcm, decoded: &decoded)
            XCTAssertTrue(decoded.contains(integersIn: 0..<192_000))
            XCTAssertEqual(pcm[179_999], 1)
            let signal = pcm[180_000...].contains { abs($0) > 0.001 }
            XCTAssertEqual(signal, i == 1)
        }
    }

    @MainActor
    func testStoredMicPairSurvivesMissingChannelCountAndManualCorrections() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Saved microphones")
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let source = try await interview(in: root)
        var item = try await library.importFile(at: source)
        var streams = try XCTUnwrap(item.audioStreams)
        guard streams.count == 2 else { return XCTFail("Expected two separate audio tracks") }
        XCTAssertEqual(streams.map(\.channels), [1, 1])
        streams[0].name = "Host mic"
        streams[1].name = nil
        streams[1].channels = 0
        item.audioStreams = streams
        XCTAssertEqual(item.likelyVoiceStreams, [0])
        project.media.append(item)
        _ = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero, streams: .merged)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close(); model.versionKeeper.flush() }
        let words = (0..<8).map { index in
            TranscriptWord(text: "Word \(index)", start: Time(seconds: Double(index) / 2), duration: Time(seconds: 0.5))
        }
        let file = Transcript(mediaID: item.id, locale: "en-US", words: words)
        try model.transcripts.saveDetected([item.id: file], streams: [item.id: [0, 1]], chosen: [item.id])
        let locale = Locale(identifier: file.locale)
        let detected = await model.detectTimelineSpeakers(locale: locale)
        XCTAssertTrue(detected, model.message ?? "Saved route was ignored")
        let result = try XCTUnwrap(model.transcripts.transcript(item.id))
        XCTAssertEqual(result.words.map(\.speaker), [0, 1, 0, 1, 0, 1, 0, 1])
        XCTAssertEqual(model.project.mediaItem(item.id)?.audioStreams, streams)
        XCTAssertTrue(model.assignTranscriptSpeaker(mediaID: item.id, words: 0...0, speaker: nil))
        model.renameSpeaker(mediaID: item.id, speaker: 1, to: "Guest")
        let corrected = try XCTUnwrap(model.transcripts.transcript(item.id))
        XCTAssertEqual(corrected.words[0].speakerCleared, true)
        XCTAssertEqual(corrected.speakers.last, "Guest")

        let reopened = EditorModel(project: project, store: store)
        defer { reopened.close(); reopened.versionKeeper.flush() }
        let repeated = await reopened.detectTimelineSpeakers(locale: locale)
        XCTAssertTrue(repeated, reopened.message ?? "Rescan failed")
        XCTAssertEqual(reopened.transcripts.transcript(item.id), corrected)
        XCTAssertEqual(reopened.transcripts.confirmedMicrophones[item.id], [0, 1])
    }
}
