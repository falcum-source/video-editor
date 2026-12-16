import EditorCore
import XCTest
@testable import Editor

final class TranscriptSpeakerCorrectionTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    @MainActor
    private func twoRecordings() throws -> EditorModel {
        var project = Project(name: "Interview")
        let track = try XCTUnwrap(project.audioTracks.first?.id)
        for name in ["First", "Second"] {
            let item = MediaItem(name: name, kind: .audio, fileName: name + ".m4a",
                                 duration: Time(seconds: 2), hasAudio: true)
            project.media.append(item)
            _ = try project.insert(media: item.id, inTrack: track, at: project.duration)
        }
        let model = EditorModel(project: project, store: ProjectStore(root: root))
        for item in project.media {
            let word = TranscriptWord(text: item.name, start: .zero, duration: Time(seconds: 1), speaker: 0)
            let file = Transcript(mediaID: item.id, locale: "en-US", words: [word], speakers: ["Ana"])
            try model.transcripts.save(file, streams: [0])
        }
        XCTAssertEqual(model.timelineTranscript.count, 2)
        return model
    }

    @MainActor
    func testExplicitlyPickingTheCurrentNumberConfirmsOnlySelectedWords() throws {
        let model = try twoRecordings()
        defer { model.close(); model.versionKeeper.flush() }
        let original = model.transcripts.all
        for id in original.keys { model.transcripts.remove(id) }
        try model.transcripts.saveDetected(original, inferred: true)
        let first = model.project.media[0].id, second = model.project.media[1].id
        XCTAssertEqual(model.transcripts.inferredSpeakerWords, [first: [0], second: [0]])
        XCTAssertTrue(model.assignTranscriptSpeaker(mediaID: first, words: 0...0, speaker: 0))
        XCTAssertEqual(model.transcripts.all, original)
        XCTAssertEqual(model.transcripts.inferredSpeakerWords, [second: [0]])
        XCTAssertTrue(model.assignTimelineSpeaker(1...1, speaker: 0))
        XCTAssertTrue(model.transcripts.inferredSpeakerWords.isEmpty)
    }

    @MainActor
    func testStaleRecordingRejectsNamesAssignmentsAndClearsTogether() throws {
        let model = try twoRecordings()
        defer { model.close(); model.versionKeeper.flush() }
        let before = model.transcripts.all
        let other = TranscriptStore(folder: model.transcripts.folder)
        var corrected = try XCTUnwrap(other.all[model.project.media[1].id])
        corrected.words[0].text = "Correction from another window"
        try other.save(corrected)

        XCTAssertFalse(model.assignTimelineSpeaker(0...1, speaker: 1, name: "Bo", naming: Set(before.keys)))
        XCTAssertNotNil(model.message)
        XCTAssertEqual(model.transcripts.all, before)
        XCTAssertEqual(TranscriptStore(folder: other.folder).all, other.all)
        model.message = nil
        XCTAssertFalse(model.assignTimelineSpeaker(0...1, speaker: nil))
        XCTAssertNotNil(model.message)
        XCTAssertEqual(model.transcripts.all, before)
        XCTAssertEqual(TranscriptStore(folder: other.folder).all, other.all)
    }

    @MainActor
    func testClearingAndReassigningBothRecordingsRetainsSavedAudio() throws {
        let model = try twoRecordings()
        defer { model.close(); model.versionKeeper.flush() }
        XCTAssertTrue(model.assignTimelineSpeaker(0...1, speaker: nil))
        XCTAssertTrue(model.transcripts.all.values.allSatisfy {
            $0.words[0].speaker == nil && $0.words[0].speakerCleared == true
        })
        let ids = Set(model.transcripts.all.keys)
        XCTAssertTrue(model.assignTimelineSpeaker(0...1, speaker: 1, name: "Bo", naming: ids))
        let saved = TranscriptStore(folder: model.transcripts.folder)
        XCTAssertEqual(saved.all, model.transcripts.all)
        XCTAssertEqual(model.timelineTranscript.map(\.speaker), [1, 1])
        for id in ids {
            let file = try XCTUnwrap(saved.all[id])
            XCTAssertEqual(file.speakers, ["Ana", "Bo"])
            XCTAssertNil(file.words[0].speakerCleared)
            XCTAssertEqual(saved.sourceStreams(id), [0])
        }
    }
}
