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
}
