import EditorCore
import XCTest
@testable import Editor

final class SpeakerScanIntegrityTests: XCTestCase {
    func testSplitMergeCyclesKeepOneCorrectionPerSourceWord() throws {
        var project = Project(name: "Interview")
        let duration = Time(seconds: 10)
        var item = MediaItem(name: "Interview", kind: .video, fileName: "clip.mov", duration: duration,
                             width: 1280, height: 720, frameRate: .fps30, hasAudio: true)
        item.audioStreams = (0..<3).map {
            MediaAudioStream(index: $0, trackID: $0 + 2, channels: 1, name: "Mic \($0)", duration: duration)
        }
        project.media.append(item)
        let picture = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        var words = (0..<20).map {
            TranscriptWord(text: "Word \($0)", start: Time(seconds: Double($0) * 0.5), duration: Time(seconds: 0.4))
        }
        words[1].speaker = 5
        words[2].speakerCleared = true
        let files = [item.id: Transcript(mediaID: item.id, locale: "en", words: words)]
        for i in 0..<32 {
            if i.isMultiple(of: 2) { _ = try project.mergeAudioStreams(picture.id) }
            else { _ = try project.separateAudioStreams(picture.id) }
            let timeline = TimelineSpeech.words(project, files: files)
            XCTAssertEqual(timeline.map(\.index), Array(words.indices))
            XCTAssertEqual(timeline.map(\.speaker), words.map(\.speaker))
            let indices = Set(CaptionTranscript.words(project, files: files).map(\.index)).sorted()
            let windows = SpeakerReadWindow.plan(words: words, indices: indices, length: duration)
            XCTAssertEqual(windows.flatMap(\.indices), words.indices.filter { $0 != 2 })
        }
    }

    @MainActor
    func testOnlySavedWordSpanningThreeClipsStillAnchorsSpeakerScan() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Continuous voice")
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let tone = root.appendingPathComponent("Voice.m4a")
        try SampleMedia.makeTone(at: tone, seconds: 1, frequency: 120)
        let item = try await library.importFile(at: tone)
        project.media.append(item)
        let clip = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero)
        let middle = try project.split(clip.id, at: Time(seconds: 0.3)).right
        _ = try project.split(middle, at: Time(seconds: 0.5))
        let word = TranscriptWord(text: "Corrected", start: Time(seconds: 0.1), duration: Time(seconds: 0.6), speaker: 0)
        let file = Transcript(mediaID: item.id, locale: "en-US", words: [word], speakers: ["Kai"])
        XCTAssertTrue(project.timelineWords([item.id: file]).isEmpty, "Each fragment has less than half the word")
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        await model.open()
        try model.transcripts.save(file)
        let completed = await model.detectTimelineSpeakers(locale: Locale(identifier: file.locale))
        XCTAssertTrue(completed, model.message ?? "The continuous recording was skipped")
        XCTAssertEqual(model.savedCaptionWords.map(\.range), [word.range])
        XCTAssertEqual(model.transcripts.transcript(item.id), file)
    }

    func testLongScanDoesNotExtendConflictingCorrections() {
        let a = SpeakerReading(pitch: 1, brightness: -12, level: -20)
        let b = SpeakerReading(pitch: 12, brightness: -12, level: -20)
        var input: [(reading: SpeakerReading, speaker: Int?)] = (0..<12_000).map {
            ($0.isMultiple(of: 2) ? a : b, nil)
        }
        input[0].speaker = 17
        input[input.count - 1].speaker = 17
        XCTAssertEqual(SpeakerReading.labels(input, reserved: []), input.map(\.speaker))
    }

    @MainActor
    func testCancellationAndStaleUnchangedAnchorNeverReportSuccess() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Interview")
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let tone = root.appendingPathComponent("Speech.m4a")
        try SampleMedia.makeTone(at: tone, seconds: 1, frequency: 120)
        let item = try await library.importFile(at: tone, name: "Voice")
        project.media.append(item)
        _ = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        await model.open()
        let locale = Locale(identifier: "en-US")
        let word = TranscriptWord(text: "Hi", start: .zero, duration: Time(seconds: 0.25), speaker: 0)
        let original = Transcript(mediaID: item.id, locale: locale.identifier, words: [word], speakers: ["Speaker 1"])
        try model.transcripts.save(original)

        let cancelled = Task { @MainActor in await model.detectTimelineSpeakers(locale: locale) }
        cancelled.cancel()
        let completed = await cancelled.value
        XCTAssertFalse(completed)
        XCTAssertFalse(model.transcriptProgress.isRunning)
        XCTAssertEqual(model.transcripts.transcript(item.id), original)

        let initial = await model.detectTimelineSpeakers(locale: locale)
        XCTAssertTrue(initial)
        let folder = model.transcripts.folder
        var correction = original
        correction.speakers[0] = "Kai"
        try TranscriptStore(folder: folder).save(correction)
        let stale = await model.detectTimelineSpeakers(locale: locale)
        XCTAssertFalse(stale)
        XCTAssertFalse(model.transcriptProgress.isRunning)
        XCTAssertEqual(TranscriptStore(folder: folder).transcript(item.id), correction)
    }
}
