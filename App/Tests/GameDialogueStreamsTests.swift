import AVFoundation
import EditorCore
import XCTest
@testable import Editor

final class GameDialogueStreamsTests: XCTestCase {
    private func write(_ url: URL, active: Bool) throws {
        let rate = 16_000
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32,
                                   interleaved: false)
        let frames = AVAudioFrameCount(13 * rate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<Int(frames) {
            samples[i] = active && i > 12 * rate ? Float(0.15 * sin(Double(i) * 0.12)) : 0
        }
        try file.write(from: buffer)
    }

    /// All silence until the last second, and only on the game track.
    private func recording(in root: URL, active: Set<Int> = [0]) async throws -> URL {
        let composition = AVMutableComposition()
        for index in 0..<4 {
            let url = root.appendingPathComponent("track-\(index).wav")
            try write(url, active: active.contains(index))
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            let source = try XCTUnwrap(tracks.first)
            let target = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio,
                                                                    preferredTrackID: kCMPersistentTrackID_Invalid))
            let range = try await source.load(.timeRange)
            try target.insertTimeRange(range, of: source, at: .zero)
        }
        let result = root.appendingPathComponent("Gameplay.mov")
        let session = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        session.outputURL = result
        session.outputFileType = .mov
        await session.export()
        XCTAssertEqual(session.status, .completed, String(describing: session.error))
        return result
    }

    @MainActor
    func testLateDialogueAndSavedChoicesUseDifferentRoutes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Game dialogue")
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let source = try await recording(in: root)
        var item = try await library.importFile(at: source)
        var metadata = try XCTUnwrap(item.audioStreams)
        guard metadata.count == 4 else { return XCTFail("Expected four tracks") }
        for i in metadata.indices { metadata[i].name = i == 0 ? "Game" : "Mic \(i)" }
        item.audioStreams = metadata
        project.media.append(item)
        try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero, streams: .merged)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close(); model.versionKeeper.flush() }
        await model.open()
        let loaded = try XCTUnwrap(model.library.entry(item.id))
        let preferred = SpeakerMicrophones.automatic(for: item).sorted()
        XCTAssertEqual(preferred, [1, 2, 3])
        let active = try await GameDialogueSpeech.activeStreams(loaded, item: item, preferred: preferred)
        XCTAssertEqual(active, [0])

        // No permission request or network call. An existing correction takes
        // precedence even when its recorded track is silent and the ID is nil.
        let word = TranscriptWord(text: "DÉJÀ VU...", start: Time(seconds: 12.2), duration: Time(seconds: 0.4))
        let saved = Transcript(mediaID: item.id, locale: "en-US", words: [word])
        try model.transcripts.saveDetected([item.id: saved], streams: [item.id: [3]], chosen: [item.id])
        let completed = await model.detectTimelineSpeakers(locale: Locale(identifier: saved.locale), gameDialogue: true)
        XCTAssertTrue(completed, model.message ?? "Anonymous words should still work")
        XCTAssertEqual(model.transcripts.all[item.id], saved)
        XCTAssertEqual(model.transcripts.confirmedMicrophones[item.id], [3])
        let restored = EditorModel(project: project, store: store)
        defer { restored.close(); restored.versionKeeper.flush() }
        let request = restored.transcriptRequest(source: item.id, locale: Locale(identifier: saved.locale))
        XCTAssertEqual(request.savedStreams(item.id), [3])
        XCTAssertTrue(request.requiresDevice(item.id, currentPreference: false))
        let url = model.library.url(item)
        try Data(contentsOf: url).write(to: url, options: .atomic)
        do {
            _ = try await GameDialogueSpeech.activeStreams(loaded, item: item, preferred: preferred)
            XCTFail("A same-path replacement must invalidate the route")
        } catch SpeakerMicrophones.Failure.changed {}
    }

    @MainActor
    func testCompletelySilentOriginalStopsBeforeSpeechRecognition() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "No audio")
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let source = try await recording(in: root, active: [])
        let item = try await library.importFile(at: source)
        project.media.append(item)
        try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero, streams: .merged)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close(); model.versionKeeper.flush() }
        let completed = await model.detectTimelineSpeakers(locale: Locale(identifier: "en-US"), gameDialogue: true)
        XCTAssertFalse(completed)
        XCTAssertEqual(model.message, TimelineTranscriber.Failure.silent.errorDescription)
        XCTAssertTrue(model.transcripts.all.isEmpty)
        XCTAssertNil(model.transcripts.sourceStreams(item.id))
    }
}
