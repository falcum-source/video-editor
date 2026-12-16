import EditorCore
import XCTest
@testable import Editor

final class CaptionSpeakerEditTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.removeItem(at: SpeakerReviewReceipt.directory(folder))
        super.tearDown()
    }

    private func fixture() throws -> (Project, UUID, Clip) {
        var project = Project(name: "Dialogue")
        let range = TimeRange(start: .zero, duration: Time(seconds: 3))
        let text = "Can we go?"
        var words = Project.wordsByLength(text, over: range, speaker: 0)
        words[1].speaker = 1
        let track = try project.addCaptions(timed: [TimedCaption(text: text, range: range, words: words)])
        return (project, track, try XCTUnwrap(project.track(track)?.clips.first))
    }

    func testMixedCaptionEditsPreserveHandAssignmentsAcrossRegroupingAndUndo() throws {
        let (project, track, original) = try fixture()
        let start = try XCTUnwrap(original.title)
        var draft = start
        draft.text = "Can we please go?"
        XCTAssertThrowsError(try CaptionDraft.titleEdit(draft, original: original, previous: nil, live: original))
        draft.text = "  Shall we go?  "
        draft.size = 0.14
        let fixed = try CaptionDraft.titleEdit(draft, original: original, previous: nil, live: original)
        XCTAssertEqual(fixed.text, draft.text)
        XCTAssertEqual(fixed.size, draft.size)
        XCTAssertEqual(fixed.words.map(\.text), ["Shall", "we", "go?"])
        XCTAssertEqual(fixed.words.map(\.speaker), [0, 1, 0])
        XCTAssertEqual(fixed.words.map(\.start), start.words.map(\.start))
        var history = History(project)
        try history.perform("Edit title") { try $0.setTitle(original.id, fixed) }
        try history.perform("Regroup") { try $0.resegmentCaptions(trackID: track, style: CaptionStyle()) }
        let grouped = try history.project.captionTrackWords(trackID: track)
        XCTAssertEqual(grouped.map { $0.word.speaker }, [0, 1, 0])
        _ = history.undo()
        XCTAssertEqual(history.project.clip(original.id)?.title, fixed)
        _ = history.undo()
        XCTAssertEqual(history.project.clip(original.id)?.title, start)
    }

    func testTypedWordsUseChosenSpeakerAndLocalAliasOnlyForOptedInWebVTT() throws {
        var (project, track, clip) = try fixture()
        let stale = try XCTUnwrap(clip.title)
        try project.setCaptionSpeaker(clip.id, speaker: 3)
        let selected = try XCTUnwrap(project.clip(clip.id))
        XCTAssertThrowsError(try CaptionDraft.titleEdit(stale, original: clip, previous: nil, live: selected))
        clip = selected
        var draft = try XCTUnwrap(clip.title)
        draft.text = "We are going now."
        let fixed = try CaptionDraft.titleEdit(draft, original: clip, previous: nil, live: clip)
        XCTAssertEqual(fixed.words.map(\.speaker), [3, 3, 3, 3])
        XCTAssertEqual(fixed.words.last?.end, clip.duration)
        try project.setTitle(clip.id, fixed)
        draft.text = "Can I go?"
        let final = try CaptionDraft.titleEdit(draft, original: clip, previous: project.clip(clip.id),
                                               live: project.clip(clip.id))
        XCTAssertEqual(final.words.map(\.start), selected.title?.words.map(\.start))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let aliases = try DialogueSpeakerNames(folder: folder, sequence: nil, track: track)
        XCTAssertTrue(aliases.current)
        try aliases.replacing(3, with: "Álex")
        XCTAssertFalse(aliases.current)
        let store = TranscriptStore(folder: folder.appendingPathComponent("Transcripts"))
        for format in [SubtitleFormat.srt, .webVTT] {
            for named in [true, false] {
                let request = SubtitlePreview.Request(project: project, folder: folder, sources: store.captionSources,
                                                      format: format, track: track, keepStyling: false, range: .whole,
                                                      speakerVoices: named)
                let text = try request.render().checkedText()
                XCTAssertTrue(text.contains("We are going now."))
                XCTAssertEqual(text.contains("<v Álex>"), format == .webVTT && named)
            }
        }
    }

    func testSimilarPickerLabelsStayDistinctWithoutAlteringTheAlias() {
        let names = [0: "Álex", 1: "alex", 2: "ＡＬＥＸ", 3: "Speaker 5", 5: "Guest"]
        let choices = (0..<6).map { DialogueSpeakerNames.choice($0, names: names) }
        XCTAssertEqual(choices[0], "Álex · Speaker 1")
        XCTAssertEqual(choices[1], "alex · Speaker 2")
        XCTAssertEqual(choices[2], "ＡＬＥＸ · Speaker 3")
        XCTAssertEqual(choices[3], "Speaker 5 · Speaker 4")
        XCTAssertEqual(choices[4], "Speaker 5")
        XCTAssertEqual(choices[5], "Guest · Speaker 6")
    }

    func testLegacySpellingAndLateRecordingOrTranscriptReplacement() throws {
        var project = Project(name: "Interview")
        let item = MediaItem(name: "Mic", kind: .audio, fileName: "mic.wav", duration: Time(seconds: 1), hasAudio: true)
        project.media = [item]
        _ = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero)
        let words = [TranscriptWord(text: "Hello", start: .zero, duration: item.duration, speaker: 1)]
        let file = Transcript(mediaID: item.id, locale: "en", words: words, speakers: ["One", "Private"])
        let transcripts = folder.appendingPathComponent("Transcripts")
        let media = folder.appendingPathComponent("Media")
        try FileManager.default.createDirectory(at: transcripts, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let audio = media.appendingPathComponent(item.fileName)
        try Data([0]).write(to: audio)
        let url = transcripts.appendingPathComponent(item.id.uuidString.lowercased() + ".JSON")
        let data = try StoredTranscript(file, streams: [0], confirmed: true, source: item.fileName).encoded()
        try data.write(to: url)
        let timed = Project.captionWords(CaptionTranscript.words(project, files: [item.id: file]))
        let track = try project.addCaptions(timed: Project.timedCaptionLines(timed, frameRate: project.settings.frameRate))
        func preview() throws -> SubtitlePreview {
            let store = TranscriptStore(folder: transcripts, media: [item])
            return try SubtitlePreview.Request(project: project, folder: folder, sources: store.captionSources,
                                               format: .webVTT, track: track, keepStyling: false, range: .whole,
                                               speakerVoices: true).render()
        }
        let first = try preview()
        XCTAssertTrue(first.checkedText().contains("<v Private>"))
        try data.write(to: url, options: .atomic)
        XCTAssertFalse(first.checkedText().contains("Private"))
        let next = try preview()
        XCTAssertTrue(next.checkedText().contains("<v Private>"))
        try Data([1]).write(to: audio, options: .atomic)
        XCTAssertFalse(next.checkedText().contains("Private"))
        XCTAssertTrue(next.checkedText().contains("Hello"))
    }
}
