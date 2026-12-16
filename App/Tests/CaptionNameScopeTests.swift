import EditorCore
import XCTest
@testable import Editor

final class CaptionNameScopeTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    func testRepeatCorrectionNeverBorrowsFromAnotherSequenceOrUnrelatedPlacement() throws {
        let store = TranscriptStore(folder: folder)
        let length = Time(seconds: 2)
        let a = MediaItem(name: "A", kind: .audio, fileName: "a.m4a", duration: length, hasAudio: true)
        let b = MediaItem(name: "B", kind: .audio, fileName: "b.m4a", duration: length, hasAudio: true)
        var project = Project(name: "Interview")
        project.media = [a, b]
        let audio = project.audioTracks[0].id
        let clip = try project.insert(media: a.id, inTrack: audio, at: .zero)
        _ = try project.nest(clipIDs: [clip.id])
        for offset in [2.0, 4.0] {
            _ = try project.insert(media: b.id, inTrack: audio, at: Time(seconds: offset))
        }
        let word = TranscriptWord(text: "Bonjour", start: Time(seconds: 0.17), duration: Time(seconds: 0.4), speaker: 0)
        try store.save(Transcript(mediaID: a.id, locale: "fr", words: [word], speakers: ["Alice"]))
        var file = Transcript(mediaID: b.id, locale: "fr", words: [word], speakers: ["Bo"])
        try store.save(file)
        let words = Project.captionWords(CaptionTranscript.words(project, files: store.all))
        let lines = Project.timedCaptionLines(words, frameRate: project.settings.frameRate)
        var history = History(project)
        let track = try history.perform("Add captions") { try $0.addCaptions(timed: lines) }
        XCTAssertEqual(history.project.track(track)?.clips.count, 2)
        func names() -> [Int: String] { store.captionSpeakerNames(in: history.project, track: track) }
        XCTAssertEqual(names()[0], "Bo")
        let inner = try XCTUnwrap(project.focused(on: XCTUnwrap(project.nested.first?.id)))
        XCTAssertEqual(store.captionSpeakerNames(in: inner)[0], "Alice")
        file.words[0].text = "Bonjour !"
        try store.save(file)
        XCTAssertEqual(names()[0], "Bo")
        file.words[0].speaker = nil
        file.words[0].speakerCleared = true
        file.speakers = ["Speaker 1"]
        try store.save(file)
        XCTAssertNil(names()[0])
        _ = history.undo()
        XCTAssertNil(names()[0])
        _ = history.redo()
        XCTAssertNil(names()[0])
        _ = try history.perform("Add another source") {
            try $0.insert(media: a.id, inTrack: audio, at: Time(seconds: 6))
        }
        XCTAssertEqual(store.captionSpeakerNames(in: history.project)[0], "Alice")
        XCTAssertNil(names()[0], "An unrelated placement cannot name the earlier repeated captions")
        try store.archiveForRelink(b.id, from: b.fileName, restoring: "replacement.m4a")
        XCTAssertNil(names()[0])
        try store.archiveForRelink(b.id, from: "replacement.m4a", restoring: b.fileName)
        XCTAssertNil(names()[0])
        _ = history.undo()
        XCTAssertNil(names()[0])
    }

    func testClearedSimultaneousVoiceCannotBorrowANameAtTheSameTime() throws {
        let store = TranscriptStore(folder: folder)
        var project = Project(name: "Crosstalk")
        let a = MediaItem(name: "A", kind: .audio, fileName: "a.m4a", duration: Time(seconds: 1), hasAudio: true)
        let b = MediaItem(name: "B", kind: .audio, fileName: "b.m4a", duration: a.duration, hasAudio: true)
        project.media = [a, b]
        _ = try project.insert(media: a.id, inTrack: project.audioTracks[0].id, at: .zero)
        let second = project.addTrack(.audio)
        _ = try project.insert(media: b.id, inTrack: second, at: .zero)
        var word = TranscriptWord(text: "Hello", start: .zero, duration: Time(seconds: 0.5), speaker: 0)
        try store.save(Transcript(mediaID: a.id, locale: "en", words: [word], speakers: ["Alice"]))
        let lines = Project.timedCaptionLines(Project.captionWords(CaptionTranscript.words(project, files: store.all)),
                                              frameRate: project.settings.frameRate)
        let track = try project.addCaptions(timed: lines)
        XCTAssertEqual(store.captionSpeakerNames(in: project, track: track)[0], "Alice")
        word.speaker = nil
        word.speakerCleared = true
        try store.save(Transcript(mediaID: b.id, locale: "en", words: [word]))
        XCTAssertNil(store.captionSpeakerNames(in: project, track: track)[0])
    }

    func testSplitKeepsNamesButUnplacedCopiesNeedTheirOwnEvidence() throws {
        var project = Project(name: "Split")
        let item = MediaItem(name: "Voice", kind: .audio, fileName: "voice.m4a", duration: Time(seconds: 6), hasAudio: true)
        project.media = [item]
        let source = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero)
        let store = TranscriptStore(folder: folder, media: project.media)
        let words = ["I", "saw", "that"].enumerated().map { i, text in
            TranscriptWord(text: text, start: Time(seconds: 0.1 + Double(i) * 0.65),
                           duration: Time(seconds: 0.41), speaker: 0)
        }
        try store.save(Transcript(mediaID: item.id, locale: "en", words: words, speakers: ["Anna"]))
        let style = CaptionStyle().withSpeakerColors(count: 2)
        let spoken = Project.captionWords(CaptionTranscript.words(project, files: store.all))
        let lines = Project.timedCaptionLines(spoken, style: style, frameRate: project.settings.frameRate)
        let track = try project.addCaptions(timed: lines, style: style)
        let title = try XCTUnwrap(project.track(track)?.clips.first)
        var history = History(project)
        func name(_ range: ExportRange = .whole) -> String? {
            store.captionSources.names(in: history.project, track: track, range: range)[0]
        }
        for clip in [source, title] {
            _ = try history.perform("Split") { try $0.split(clip.id, at: Time(seconds: 0.56)) }
            XCTAssertEqual(name(), "Anna")
            _ = history.undo()
            XCTAssertEqual(name(), "Anna")
            _ = history.redo()
            XCTAssertEqual(name(), "Anna")
            for part in try XCTUnwrap(history.project.track(track)).clips {
                XCTAssertEqual(part.title?.color, title.title?.color)
            }
            _ = history.undo()
        }
        _ = try history.perform("Trim") { try $0.trimStart(title.id, to: Time(seconds: 0.65)) }
        XCTAssertNil(name(), "A trim that moves all word onsets no longer matches the recording")
        _ = history.undo()
        let copy = try history.perform("Duplicate") { try $0.duplicate(title.id) }
        XCTAssertNil(name())
        XCTAssertEqual(name(.clip(title.id)), "Anna")
        XCTAssertNil(name(.clip(copy.id)))
        try history.perform("Disable") { try $0.setClipEnabled(copy.id, to: false) }
        XCTAssertEqual(name(), "Anna")
        _ = history.undo()
        XCTAssertNil(name())
    }

    func testLateRenameAndNewMicrophoneCannotExportOldIdentity() throws {
        var project = Project(name: "Shared")
        let item = MediaItem(name: "Voice", kind: .audio, fileName: "voice.m4a", duration: Time(seconds: 2), hasAudio: true)
        project.media = [item]
        _ = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero)
        let first = TranscriptStore(folder: folder, media: project.media)
        let word = TranscriptWord(text: "Hi", start: .zero, duration: Time(seconds: 0.5), speaker: 0)
        var file = Transcript(mediaID: item.id, locale: "en", words: [word], speakers: ["Private"])
        try first.saveDetected([item.id: file], streams: [item.id: [1]], chosen: [item.id])
        let words = Project.captionWords(CaptionTranscript.words(project, files: first.all))
        let track = try project.addCaptions(timed: Project.timedCaptionLines(words, frameRate: project.settings.frameRate))
        let second = TranscriptStore(folder: folder, media: project.media)
        func name(_ store: TranscriptStore) -> String? {
            store.captionSources.names(in: project, track: track, range: .whole)[0]
        }
        XCTAssertEqual(name(second), "Private")
        file.speakers = ["Guest"]
        try first.save(file)
        XCTAssertEqual(name(first), "Guest")
        XCTAssertNil(name(second))
        let third = TranscriptStore(folder: folder, media: project.media)
        XCTAssertEqual(name(third), "Guest")
        try first.save(file, streams: [0])
        XCTAssertNil(name(third), "Changing only the microphone invalidates the earlier editor's preview")
        XCTAssertEqual(name(first), "Guest")
    }

    func testDetachedNamesCheckNewFilesAtExport() throws {
        var project = Project(name: "Detached")
        let words = [TranscribedWord(text: "Hi", start: .zero, duration: Time(seconds: 1), speaker: 0)]
        let track = try project.addCaptions(timed: Project.timedCaptionLines(words, frameRate: project.settings.frameRate))
        let first = TranscriptStore(folder: folder)
        try first.save(Transcript(mediaID: UUID(), locale: "en", words: [], speakers: ["Anna"]))
        let second = TranscriptStore(folder: folder)
        func name() -> String? { second.captionSources.names(in: project, track: track, range: .whole)[0] }
        XCTAssertEqual(name(), "Anna")
        try first.save(Transcript(mediaID: UUID(), locale: "en", words: [], speakers: ["Guest"]))
        XCTAssertNil(name())
    }
}
