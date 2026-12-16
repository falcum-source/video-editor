import EditorCore
import XCTest
@testable import Editor

final class CaptionCorrectionTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    func testOccupiedUnnamedNumbersNeverBorrowAnotherRecordingsName() throws {
        let store = TranscriptStore(folder: folder)
        let word = TranscriptWord(text: "Hello", start: .zero, duration: Time(seconds: 1), speaker: 0)
        let named = Transcript(mediaID: UUID(), locale: "en", words: [word], speakers: ["Mira"])
        var other = Transcript(mediaID: UUID(), locale: "en", words: [], speakers: ["Speaker 1", "Jules"])
        try store.save(named)
        try store.save(other)
        // A placeholder padding an unused index is harmless.
        XCTAssertEqual(store.captionSpeakerNames[0], "Mira")
        other.words = [word]
        for names in [["Speaker 1", "Jules"], [" "], []] {
            other.speakers = names
            try store.save(other)
            XCTAssertEqual(store.captionSpeakerNames[0], "Speaker 1")
            XCTAssertEqual(TranscriptStore(folder: folder).captionSpeakerNames[0], "Speaker 1")
        }
        other.speakers = ["Mira"]
        try store.save(other)
        XCTAssertEqual(store.captionSpeakerNames[0], "Mira")
        other.speakers = ["Jules"]
        try store.save(other)
        XCTAssertEqual(store.captionSpeakerNames[0], "Speaker 1")
    }

    func testCorrectedSavedTextKeepsIntentionalCaseAndPunctuation() throws {
        var project = Project(name: "Correction")
        let second = Time(seconds: 1)
        func line(_ text: String) -> TimedCaption {
            TimedCaption(text: text, range: TimeRange(start: .zero, duration: second),
                         words: [TranscribedWord(text: text, start: .zero, duration: second, speaker: 0)])
        }
        let id = try project.addCaptions(timed: [line("us.")])
        XCTAssertEqual(CaptionGenerationReview.duplicate([line("us.")], in: project, fromTranscript: true)?.id, id)
        for text in ["us?", "US.", "US?"] {
            XCTAssertEqual(CaptionGenerationReview.duplicate([line(text)], in: project)?.id, id)
            XCTAssertNil(CaptionGenerationReview.duplicate([line(text)], in: project, fromTranscript: true))
        }
    }

    func testTranslatedTieKeepsSourceSpeakersAndDoesNotExportAnotherRecordingsName() throws {
        let store = TranscriptStore(folder: folder)
        let word = TranscriptWord(text: "Hello", start: .zero, duration: t(0.5), speaker: 0)
        try store.save(Transcript(mediaID: UUID(), locale: "en", words: [word], speakers: ["Mira"]))
        try store.save(Transcript(mediaID: UUID(), locale: "en", words: [word], speakers: []))
        var project = Project(name: "Overlap")
        let line = TimedCaption(text: "Hello there", range: TimeRange(start: .zero, duration: t(1)), words: [
            TranscribedWord(text: "Hello", start: .zero, duration: t(0.5), speaker: 0),
            TranscribedWord(text: "there", start: t(0.5), duration: t(0.5), speaker: 1)
        ])
        let id = try project.addCaptions(timed: [line])
        let request = try XCTUnwrap(CaptionTranslationRequest(project: project, trackID: id))
        let clip = try XCTUnwrap(request.lines.first?.id)
        let result = try request.placed(in: project, answers: [clip: "Buenos días"], language: "es",
                                        style: CaptionStyle(), hideSource: false)
        // Translations have one speaker per cue. A tie takes the first
        // speaker under the shared rule. Both original words remain intact.
        XCTAssertEqual(result.project.clip(clip)?.title?.words.map(\.speaker), [0, 1])
        let translated = try XCTUnwrap(result.project.track(result.id)?.clips.first?.title)
        XCTAssertEqual(translated.words.map(\.speaker), [0, 0])
        let cues = result.project.subtitleCues(SubtitleOptions(trackID: result.id, speakerNames: store.captionSpeakerNames))
        let text = SubtitleWriter.text(cues, format: .webVTT)
        XCTAssertTrue(text.contains("<v Speaker 1>"), text)
        XCTAssertFalse(text.contains("Mira"), text)
    }

    private func t(_ seconds: Double) -> Time { Time(seconds: seconds) }

    func testRepeatedLinkedMicsKeepOneCorrectionPerAppearanceThroughTranslation() throws {
        var project = Project(name: "Interview")
        let second = Time(seconds: 1)
        var media = MediaItem(name: "Talk", kind: .video, fileName: "talk.mov", duration: Time(seconds: 4),
                              width: 1280, height: 720, frameRate: .fps30, hasAudio: true)
        media.audioStreams = [MediaAudioStream(index: 0, trackID: 2, channels: 1),
                              MediaAudioStream(index: 1, trackID: 3, channels: 1)]
        project.media = [media]
        let track = try XCTUnwrap(project.videoTracks.first?.id)
        for start in [Time.zero, media.duration] {
            _ = try project.insert(media: media.id, inTrack: track, at: start, streams: .separate)
        }
        var file = Transcript(mediaID: media.id, locale: "en", words: [
            TranscriptWord(text: "us.", start: .zero, duration: second, speaker: 0),
            TranscriptWord(text: "Hello", start: Time(seconds: 2), duration: second, speaker: 0)
        ], speakers: ["Mira", "Jules"])
        func lines() -> [TimedCaption] {
            let spoken = CaptionTranscript.words(project, files: [media.id: file])
            return Project.timedCaptionLines(Project.captionWords(spoken), frameRate: project.settings.frameRate)
        }
        let original = try project.addCaptions(timed: lines())
        file.words[0].text = "US?"
        let corrected = lines()
        XCTAssertNil(CaptionGenerationReview.duplicate(corrected, in: project, fromTranscript: true))
        file.words[0].speaker = 1
        let revised = lines()
        XCTAssertEqual(revised.flatMap(\.words).map(\.speaker), [1, 0, 1, 0])
        let id = try project.addCaptions(timed: revised)
        XCTAssertEqual(CaptionGenerationReview.duplicate(revised, in: project, fromTranscript: true)?.id, id)
        let request = try XCTUnwrap(CaptionTranslationRequest(project: project, trackID: id))
        XCTAssertEqual(request.lines.map(\.text), ["US?", "Hello", "US?", "Hello"])
        let answers = Dictionary(uniqueKeysWithValues: request.lines.map { ($0.id, $0.text == "US?" ? "EEUU?" : "Hola") })
        let result = try request.placed(in: project, answers: answers, language: "es", style: CaptionStyle(),
                                        hideSource: false)
        let translated = try XCTUnwrap(result.project.track(result.id))
        XCTAssertEqual(translated.clips.compactMap { $0.title?.words.first?.speaker }, [1, 0, 1, 0])
        XCTAssertEqual(result.project.track(original), project.track(original))
        XCTAssertEqual(result.project.track(id), project.track(id))
    }
}
