import EditorCore
import XCTest
@testable import Editor

final class CaptionNameExportTests: XCTestCase {
    @MainActor
    func testRootExportUsesRootNamesWhileNestedSequenceIsOpen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var project = try store.create(name: "Interview")
        let a = MediaItem(name: "A", kind: .audio, fileName: "a.m4a", duration: Time(seconds: 1), hasAudio: true)
        let b = MediaItem(name: "B", kind: .audio, fileName: "b.m4a", duration: a.duration, hasAudio: true)
        project.media = [a, b]
        let audio = project.audioTracks[0].id
        let clip = try project.insert(media: a.id, inTrack: audio, at: .zero)
        let nested = try project.nest(clipIDs: [clip.id])
        for offset in [1.0, 2.0] {
            _ = try project.insert(media: b.id, inTrack: audio, at: Time(seconds: offset))
        }
        let word = TranscriptWord(text: "Hello", start: .zero, duration: Time(seconds: 0.4), speaker: 0)
        var file = Transcript(mediaID: b.id, locale: "en", words: [word], speakers: ["Bo"])
        let words = CaptionTranscript.words(project, files: [b.id: file])
        let lines = Project.timedCaptionLines(Project.captionWords(words), frameRate: project.settings.frameRate)
        let track = try project.addCaptions(timed: lines)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        try model.transcripts.save(Transcript(mediaID: a.id, locale: "en", words: [word], speakers: ["Alice"]))
        try model.transcripts.save(file)
        let scanned = await model.detectTimelineSpeakers(locale: Locale(identifier: "en"), gameDialogue: true)
        XCTAssertFalse(scanned)
        XCTAssertTrue(model.message?.contains("Full mix") == true)
        XCTAssertTrue(model.openSequence(nested))
        XCTAssertEqual(model.captionSpeakerNames[0], "Alice")
        func export() -> String { model.subtitleText(format: .webVTT, track: track, speakerVoices: true) }
        XCTAssertEqual(export().components(separatedBy: "<v Bo>").count, 3)
        file.words[0].speaker = nil
        file.words[0].speakerCleared = true
        file.speakers = ["Speaker 1"]
        try model.transcripts.save(file)
        XCTAssertEqual(export().components(separatedBy: "<v Speaker 1>").count, 3)
        XCTAssertFalse(export().contains("Alice"))
        let names = try DialogueSpeakerNames(folder: store.folder(project.id), sequence: nil, track: track)
        try names.replacing(0, with: "Guest")
        XCTAssertEqual(export().components(separatedBy: "<v Guest>").count, 3)
        XCTAssertFalse(model.subtitleText(format: .webVTT, track: track).contains("<v "))
    }
}
