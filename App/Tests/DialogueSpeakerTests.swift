import EditorCore
import XCTest
@testable import Editor

final class DialogueSpeakerTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func fixture() throws -> (Project, Track) {
        var project = Project(name: "Voices")
        let rows: [[Int?]] = [[0], [1], [0, 1], [1, 0, 1], [nil], [0], [63, 7]]
        let captions = rows.enumerated().map { n, speakers -> TimedCaption in
            let range = TimeRange(start: Time(seconds: Double(n)), duration: Time(seconds: 1))
            var words = Project.wordsByLength("One two three".split(separator: " ").prefix(speakers.count)
                .joined(separator: " "), over: range)
            for i in words.indices { words[i].speaker = speakers[i] }
            return TimedCaption(text: words.map(\.text).joined(separator: " "), range: range, words: words)
        }
        try project.addCaptions(timed: captions)
        let id = try project.addCaptions(timed: captions, style: GameDialogue.preset.style)
        let t = try XCTUnwrap(project.tracks.firstIndex(where: { $0.id == id }))
        for i in rows.indices {
            let clip = project.tracks[t].clips[i]
            var title = try XCTUnwrap(clip.title)
            GameDialogue.apply(GameDialogue.color(for: rows[i][0]), to: &title)
            project.tracks[t].clips[i].title = title
        }
        project.tracks[t].clips[2].transform.x = 0.21
        project.tracks[t].clips[5].title?.fontName = "HelveticaNeue"
        project.tracks[t].clips[5].title?.color = .white
        try FileManager.default.createDirectory(at: root.appendingPathComponent(project.id.uuidString),
                                                withIntermediateDirectories: true)
        return (project, project.tracks[t])
    }

    private func list(_ project: Project, _ track: Track) throws -> DialogueSpeakers {
        try DialogueSpeakers(scope: .init(projectID: project.id, sequence: project.focusedSequence, track: track),
                             folder: root.appendingPathComponent(project.id.uuidString))
    }

    func testRecolourPreservesTimingMixedWordsAndOtherTracksAcrossSaveAndUndo() throws {
        let (original, track) = try fixture()
        let speakers = try list(original, track)
        XCTAssertEqual(Set(speakers.voices.keys), [0, 1, 7, 63])
        XCTAssertTrue(speakers.hasUnassigned)
        XCTAssertEqual(speakers.voices[0]?.count, 3)
        XCTAssertTrue(speakers.voices[0]?.mixedColors == true)
        XCTAssertEqual(speakers.voices[7]?.count, 0)
        let chosen = GameDialogue.palette[3]
        var history = History(original)
        try history.perform("Speaker colour") { try speakers.apply(id: 0, name: "  Ana  ", color: chosen, to: &$0) }
        let saved = try ProjectFile.decode(ProjectFile.encode(history.project))
        var expected = original
        let t = try XCTUnwrap(original.tracks.firstIndex(where: { $0.id == track.id }))
        for i in [0, 2] {
            expected.tracks[t].clips[i].title?.outline = chosen
            expected.tracks[t].clips[i].title?.extrude = CaptionSpeakerStyle.extrusion(of: chosen)
        }
        expected.tracks[t].clips[5].title?.color = chosen
        XCTAssertEqual(saved, expected)
        XCTAssertTrue(saved.problems().isEmpty)
        let reopened = try list(saved, saved.tracks[t])
        XCTAssertEqual(reopened.aliases.values, [0: "Ana"])
        XCTAssertEqual(reopened.voices[0]?.color, chosen)
        XCTAssertEqual(reopened.assignment(0, for: track.clips[4])?.speakerStyles.first?.outline, chosen)
        XCTAssertTrue(history.undo())
        XCTAssertEqual(history.project, original)
        XCTAssertFalse(history.canUndo)
        XCTAssertTrue(history.redo())
        XCTAssertEqual(history.project, saved)
    }

    @MainActor
    func testAssignAndClearUseThisTracksInkAndKeepTheSelectedCaptionTiming() throws {
        let (project, track) = try fixture()
        let store = ProjectStore(root: root)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        let custom = RGBA(0.26, 0.9, 0.66)
        let initial = try list(project, track)
        XCTAssertTrue(model.changeDialogueSpeaker(1, name: "", color: custom, in: initial))
        let coloured = model.project
        let live = try XCTUnwrap(coloured.track(track.id))
        let original = live.clips[4]
        let current = try list(coloured, live)
        XCTAssertTrue(model.setCaptionSpeaker(original.id, speaker: 1, style: current.assignment(1, for: original)))
        let assigned = try XCTUnwrap(model.project.clip(original.id))
        var expected = original
        expected.title?.words[0].speaker = 1
        expected.title?.outline = custom
        expected.title?.extrude = CaptionSpeakerStyle.extrusion(of: custom)
        XCTAssertEqual(assigned, expected)
        let next = try list(model.project, XCTUnwrap(model.project.track(track.id)))
        XCTAssertTrue(model.setCaptionSpeaker(assigned.id, speaker: nil, style: next.assignment(nil, for: assigned)))
        XCTAssertEqual(model.project, coloured)
        model.undo()
        XCTAssertEqual(model.project.clip(original.id), assigned)
        model.undo()
        XCTAssertEqual(model.project, coloured)
        model.undo()
        XCTAssertEqual(model.project, project)
    }

    @MainActor
    func testNamesAreLocalAndOnlyTravelInOptedInWebVTTSpeakerLabels() throws {
        let (project, track) = try fixture()
        let list = try list(project, track)
        let other = try XCTUnwrap(project.captionTracks.last)
        let name = "Zoë"
        let store = ProjectStore(root: root)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        XCTAssertTrue(model.changeDialogueSpeaker(1, name: name, color: nil, in: list))
        XCTAssertEqual(model.project, project)
        XCTAssertFalse(model.canUndo)
        XCTAssertTrue(model.subtitleText(format: .webVTT, track: track.id, speakerVoices: true).contains("<v Zoë>"))
        XCTAssertTrue(model.subtitleText(format: .webVTT, speakerVoices: true).contains("<v Zoë>"))
        XCTAssertFalse(model.subtitleText(format: .webVTT, track: track.id).contains(name))
        XCTAssertFalse(model.subtitleText(format: .webVTT, track: other.id, speakerVoices: true).contains(name))
        XCTAssertFalse(model.subtitleText(format: .srt, track: track.id, speakerVoices: true).contains(name))
        XCTAssertFalse(ProjectArchive.includes(list.aliases.file.lastPathComponent))
        let nested = try DialogueSpeakerNames(folder: store.folder(project.id), sequence: UUID(), track: track.id)
        XCTAssertTrue(nested.values.isEmpty)
        XCTAssertTrue(model.captionSpeakerNames.isEmpty)
        let current = try self.list(project, track)
        XCTAssertTrue(model.changeDialogueSpeaker(1, name: "", color: nil, in: current))
        XCTAssertTrue(model.subtitleText(format: .webVTT, track: track.id, speakerVoices: true).contains("<v Speaker 2>"))
    }

    @MainActor
    func testWebVTTQuotesAliasesAndLimitsThemToEnabledLinesInsideTheChosenRange() throws {
        var (project, track) = try fixture()
        let t = try XCTUnwrap(project.tracks.firstIndex(where: { $0.id == track.id }))
        project.tracks[t].clips[3].isEnabled = false
        track = project.tracks[t]
        let store = ProjectStore(root: root)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        try model.transcripts.save(Transcript(mediaID: UUID(), locale: "en", words: [],
                                              speakers: ["Alice", "Private name"]))
        let speakers = try list(project, track)
        XCTAssertFalse(model.changeDialogueSpeaker(1, name: "One\r\nTwo", color: nil, in: speakers))
        let alias = "Zoë & Jo </v><v Extra> -->"
        XCTAssertTrue(model.changeDialogueSpeaker(1, name: alias, color: nil, in: speakers))
        XCTAssertEqual(model.captionSpeakerNames[1], "Private name")
        let full = model.subtitleText(format: .webVTT, track: track.id, speakerVoices: true)
        XCTAssertTrue(full.contains("<v Zoë &amp; Jo &lt;/v&gt;&lt;v Extra&gt; --&gt;>"))
        XCTAssertFalse(full.contains("<v Extra>"))
        XCTAssertFalse(full.contains("Private name"))
        XCTAssertFalse(model.subtitleText(format: .plainText, track: track.id, speakerVoices: true).contains("Zoë"))
        for index in [0, 2, 3, 4] {
            let text = model.subtitleText(format: .webVTT, track: track.id, range: .clip(track.clips[index].id),
                                          speakerVoices: true)
            XCTAssertFalse(text.contains("Zoë"))
        }
        let file = try model.exportSubtitles(format: .webVTT, track: track.id, speakerVoices: true)
        defer { CaptionExport.finishSharing(file) }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), full)
        try Data("damaged".utf8).write(to: speakers.aliases.file, options: .atomic)
        let safe = model.subtitleText(format: .webVTT, track: track.id, speakerVoices: true)
        XCTAssertFalse(safe.contains("Private name"))
        XCTAssertTrue(safe.contains("<v Speaker 2>"))
    }

    func testFailedSaveAndStaleListDoNotRecolourOrOverwriteNames() throws {
        let (project, track) = try fixture()
        let speakers = try list(project, track)
        var history = History(project)
        func attempt(_ draft: DialogueSpeakers) throws {
            try history.perform("Speaker colour") {
                try draft.apply(id: 1, name: "Ada", color: GameDialogue.palette[2], to: &$0)
            }
        }
        try speakers.aliases.replacing(1, with: "Other window")
        XCTAssertThrowsError(try attempt(speakers))
        XCTAssertEqual(history.project, project)
        XCTAssertFalse(history.canUndo)
        let current = try list(project, track)
        XCTAssertEqual(current.aliases.values, [1: "Other window"])
        try Data("unreadable".utf8).write(to: current.aliases.file, options: .atomic)
        XCTAssertThrowsError(try attempt(current))
        XCTAssertEqual(history.project, project)
        XCTAssertFalse(history.canUndo)
        XCTAssertEqual(try Data(contentsOf: current.aliases.file), Data("unreadable".utf8))
    }

    func testPlainCaptionFillDoesNotBecomeAWhiteDialogueOutline() throws {
        var (project, track) = try fixture()
        let t = try XCTUnwrap(project.tracks.firstIndex(where: { $0.id == track.id }))
        project.tracks[t].clips[6].title?.fontName = "HelveticaNeue"
        track = project.tracks[t]
        let speakers = try list(project, track)
        XCTAssertEqual(speakers.voices[63]?.color, .white)
        XCTAssertEqual(speakers.assignment(63, for: track.clips[4])?.speakerStyles.first?.outline,
                       GameDialogue.color(for: 63))
        XCTAssertEqual(speakers.assignment(63, for: track.clips[5])?.speakerStyles.first?.color, .white)
    }

    func testLockedReplacedOrUnassignedSpeakersRefuseChanges() throws {
        let (project, track) = try fixture()
        let speakers = try list(project, track)
        var copy = project
        let t = try XCTUnwrap(project.tracks.firstIndex(where: { $0.id == track.id }))
        copy.tracks[t].locked = true
        let locked = try list(copy, copy.tracks[t])
        XCTAssertThrowsError(try locked.apply(id: 1, name: "Ada", color: .white, to: &copy))
        copy.tracks[t].locked = false
        copy.tracks[t].clips[0].title?.words[0].speaker = nil
        XCTAssertThrowsError(try speakers.apply(id: 0, name: "Ada", color: .white, to: &copy))
        copy = project
        for id in [-1, 4, 7, 64, Int.max] {
            XCTAssertThrowsError(try speakers.apply(id: id, name: "Ada", color: .white, to: &copy))
        }
        XCTAssertNil(speakers.assignment(Int.max, for: track.clips[4]))
        XCTAssertEqual(speakers.assignment(nil, for: track.clips[1])?.title.outline, GameDialogue.color(for: nil))
        XCTAssertEqual(speakers.assignment(63, for: track.clips[4])?.speakerStyles.first?.speaker, 63)
        XCTAssertEqual(copy, project)
        XCTAssertTrue(try list(project, track).aliases.values.isEmpty)
    }
}
