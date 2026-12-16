import EditorCore
import XCTest
@testable import Editor

/// Pro captions on a real model (EditorModel+Captions.swift, CaptionTranslation.swift): captions from the
/// transcript with speakers, cutting a track again, bleep markers, subtitle voices and the translation check.
final class CaptionEngineTests: XCTestCase {
    private var root = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("captions-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func openDemo() async throws -> EditorModel {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let project = try await SampleMedia.makeDemoProject(in: store)
        let model = await MainActor.run { EditorModel(project: project, store: store) }
        await model.open()
        return model
    }

    /// Every file with sound on the timeline gets a transcript: two speakers taking turns, a swear word in it.
    @MainActor
    private func transcribeByHand(_ model: EditorModel) throws {
        let said = ["hello", "there", "shit", "we", "won", "New", "York", "20", "kills", "today"]
        for id in model.untranscribedMedia {
            let words = (0..<40).map { i in
                TranscriptWord(text: said[i % said.count], start: Time(seconds: Double(i) * 0.4),
                               duration: Time(seconds: 0.3), speaker: (i / 5) % 2)
            }
            try model.transcripts.save(Transcript(mediaID: id, locale: "en-US", words: words, speakers: ["Ana", "Bo"]))
        }
    }

    func testCaptionCommandUsesPrivateDefaultUntilExplicitlyChanged() throws {
        let suite = "caption-privacy-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(CaptionSpeechPrivacy.localOnly(in: defaults))
        defaults.set(false, forKey: CaptionSpeechPrivacy.key)
        XCTAssertFalse(CaptionSpeechPrivacy.localOnly(in: defaults))
        defaults.set(true, forKey: CaptionSpeechPrivacy.key)
        XCTAssertTrue(CaptionSpeechPrivacy.localOnly(in: defaults))
    }

    func testCaptionLanguageHonoursRegionAndNeverChangesSpokenLanguage() {
        let local = RecognitionLanguage(id: "nl-NL", name: "Dutch", onDevice: true)
        let remote = RecognitionLanguage(id: "nl-BE", name: "Flemish", onDevice: false)
        let offered = [remote, local]
        XCTAssertEqual(CaptionGenerationReview.language(for: "nl_be", available: offered), remote)
        XCTAssertEqual(CaptionGenerationReview.language(for: "nl", available: offered), local)
        XCTAssertNil(CaptionGenerationReview.language(for: "de-DE", available: offered))
        XCTAssertNil(CaptionGenerationReview.language(for: "nl", available: []))
    }

    func testCaptionLanguageKeepsTheRequestedWritingSystem() {
        let simplified = RecognitionLanguage(id: "zh-CN", name: "Simplified", onDevice: true)
        let traditional = RecognitionLanguage(id: "zh-TW", name: "Traditional", onDevice: false)
        let offered = [simplified, traditional]
        XCTAssertEqual(CaptionGenerationReview.language(for: "zh_Hant_TW", available: offered), traditional)
        XCTAssertEqual(CaptionGenerationReview.language(for: "zh-Hans", available: offered), simplified)
        XCTAssertNil(CaptionGenerationReview.language(for: "zh-Hant", available: [simplified]))
        let serbian = RecognitionLanguage(id: "sr-Cyrl-RS", name: "Serbian Cyrillic", onDevice: true)
        XCTAssertNil(CaptionGenerationReview.language(for: "sr-Latn-RS", available: [serbian]))
    }

    func testRecognitionAndPickerAgreeOnScriptWithoutForcingBareLanguage() {
        let cn = Locale(identifier: "zh_CN")
        let tw = Locale(identifier: "zh_TW")
        let hk = Locale(identifier: "zh_HK")
        XCTAssertEqual(SpeechLocalePreference("zh-Hant-TW").candidates([cn, hk, tw]), [tw, hk])
        XCTAssertEqual(SpeechLocalePreference("zh-Hant").candidates([cn]), [])
        XCTAssertEqual(SpeechLocalePreference("zh-TW").candidates([cn, hk]), [hk])
        XCTAssertEqual(SpeechLocalePreference("zh").candidates([tw]), [tw])
        let latin = RecognitionLanguage(id: "sr-Latn-RS", name: "Latin", onDevice: true)
        let cyrillic = RecognitionLanguage(id: "sr-Cyrl-RS", name: "Cyrillic", onDevice: false)
        let variants = [cyrillic, latin]
        XCTAssertEqual(CaptionGenerationReview.language(for: "sr", available: variants), latin)
        XCTAssertEqual(CaptionGenerationReview.language(for: "sr-Cyrl", available: variants), cyrillic)
        XCTAssertEqual(SpeechLocalePreference("sr-Latn").candidates(variants.map { $0.locale }), [latin.locale])
        let gb = Locale(identifier: "en-GB"), us = Locale(identifier: "en-US")
        XCTAssertEqual(SpeechLocalePreference("en-BE").candidates([us, gb]), [gb, us])
        XCTAssertEqual(SpeechLocalePreference("en-US").candidates([gb, us]), [us, gb])
    }

    @MainActor
    func testQuietGapConfirmationRejectsAnInterveningCorrectionAndPreservesTheRoute() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Voice")
        let file = MediaItem(name: "Interview", kind: .audio, fileName: "interview.wav",
                             duration: Time(seconds: 16), hasAudio: true)
        project.media = [file]
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        let tracks = try ReviewedAudioFixture.install([1], for: file, in: model, speech: true)
        defer { withExtendedLifetime(tracks) {} }
        let hello = TranscriptWord(text: "Hello", start: .zero, duration: Time(seconds: 0.4))
        let later = TranscriptWord(text: "Kay", start: Time(seconds: 10), duration: Time(seconds: 0.3))
        let saved = Transcript(mediaID: file.id, locale: "en", words: [hello, later])
        let result = Transcript(mediaID: file.id, locale: "en", words: [hello])
        try model.transcripts.save(saved, streams: [0])
        let locale = Locale(identifier: "en")
        var review = TranscriptReplacement(request: model.transcriptRequest(source: file.id, locale: locale),
                                           result: result, streams: [0], missed: later.start, run: model.transcriptProgress.run)
        model.correctTranscriptWord(mediaID: file.id, index: 1, to: "Kai")
        await model.acceptTranscriptReplacement(review)
        XCTAssertEqual(model.transcript(of: file.id)?.text, "Hello Kai")
        XCTAssertNotNil(model.message)
        model.message = nil
        review = TranscriptReplacement(request: model.transcriptRequest(source: file.id, locale: locale),
                                       result: result, streams: [0], missed: later.start, run: model.transcriptProgress.run)
        await model.acceptTranscriptReplacement(review)
        XCTAssertNil(model.message)
        XCTAssertEqual(model.transcript(of: file.id), result)
        XCTAssertEqual(model.transcripts.sourceStreams(file.id), [0])
    }

    func testSavedBookendWordsDoNotHideMissingMiddle() throws {
        var project = Project(name: "Interview")
        let file = MediaItem(name: "Voice", kind: .audio, fileName: "voice.m4a", duration: Time(seconds: 56), hasAudio: true)
        project.media = [file]
        try project.insert(media: file.id, inTrack: project.audioTracks[0].id, at: .zero)
        func warning(_ times: [Int]) -> String? {
            let words = times.map { TranscriptWord(text: "Hi", start: Time(seconds: Double($0)), duration: Time(seconds: 0.5)) }
            return CaptionGenerationReview.warning(in: project, transcripts: [
                file.id: Transcript(mediaID: file.id, locale: "en", words: words)
            ])
        }
        XCTAssertNotNil(warning([0, 1, 54, 55]))
        XCTAssertNil(warning(Array(0...12) + Array(43...55)))
        XCTAssertNil(warning(Array(stride(from: 0, through: 55, by: 3))))
    }

    func testSparseTranscriptAndRepeatedLastLine() throws {
        var p = Project(name: "Gameplay")
        let item = MediaItem(name: "Recording", kind: .audio, fileName: "voice.m4a",
                             duration: Time(seconds: 56), hasAudio: true)
        p.media.append(item)
        let audio = try XCTUnwrap(p.audioTracks.first)
        _ = try p.insert(media: item.id, inTrack: audio.id, at: .zero)
        let word = TranscriptWord(text: "Finally!", start: Time(seconds: 54), duration: Time(seconds: 1))
        let file = Transcript(mediaID: item.id, locale: "en", words: [word])
        XCTAssertNotNil(CaptionGenerationReview.warning(in: p, transcripts: [item.id: file]))
        let empty = Transcript(mediaID: item.id, locale: "en", words: [])
        XCTAssertNotNil(CaptionGenerationReview.warning(in: p, transcripts: [item.id: empty]))
        XCTAssertNil(CaptionGenerationReview.warning(in: p, transcripts: [:]))
        let line = TimedCaption(text: "Finally!", range: word.range)
        let id = try p.addCaptions(timed: [line])
        let repeated = TimedCaption(text: "finally", range: TimeRange(start: Time(seconds: 54.1), duration: word.duration))
        XCTAssertEqual(CaptionGenerationReview.duplicate([repeated], in: p)?.id, id)
        _ = try p.addCaptions(timed: [line])
        let first = try XCTUnwrap(p.captionTracks.first?.id)
        let index = try XCTUnwrap(p.tracks.firstIndex { $0.id == first })
        p.tracks[index].hidden = true
        XCTAssertEqual(CaptionGenerationReview.duplicate([repeated], in: p)?.hidden, false)
        p.tracks[index].hidden = false
        let different = TimedCaption(text: "Earlier", range: word.range)
        XCTAssertNil(CaptionGenerationReview.duplicate([different], in: p))
        var track = try XCTUnwrap(p.track(id))
        XCTAssertTrue(CaptionGenerationReview.canHide(track))
        track.locked = true
        XCTAssertFalse(CaptionGenerationReview.canHide(track))
        track.locked = false
        track.clips[0].title = nil
        XCTAssertFalse(CaptionGenerationReview.canHide(track))
    }

    func testRepeatedCaptionChecksEachSpeakerIncludingClearedWords() throws {
        var project = Project(name: "Interview")
        let second = Time(seconds: 1)
        func line(_ first: Int?, _ last: Int?) -> TimedCaption {
            let phrase = TranscribedWord(text: "Hi there", start: .zero, duration: second, speaker: first)
            let reply = TranscribedWord(text: "Hello", start: second, duration: second, speaker: last)
            return TimedCaption(text: "Hi there Hello", range: TimeRange(start: .zero, duration: Time(seconds: 2)),
                                words: [phrase, reply])
        }
        let plain = try project.addCaptions(timed: [line(nil, nil)])
        XCTAssertNil(CaptionGenerationReview.duplicate([line(0, 1)], in: project))
        let labelled = try project.addCaptions(timed: [line(0, 1)])
        XCTAssertEqual(CaptionGenerationReview.duplicate([line(0, 1)], in: project)?.id, labelled)
        XCTAssertEqual(CaptionGenerationReview.duplicate([line(nil, nil)], in: project)?.id, plain)
        XCTAssertNil(CaptionGenerationReview.duplicate([line(1, 0)], in: project))
        XCTAssertNil(CaptionGenerationReview.duplicate([line(0, nil)], in: project))
        XCTAssertNil(CaptionGenerationReview.duplicate([line(nil, 1)], in: project))
    }

    func testCaptionsFromTheTranscriptCutAgainAndBleeps() async throws {
        let model = try await openDemo()
        await MainActor.run {
            defer { model.close() }
            XCTAssertFalse(model.captionsFromTranscript())          // nothing transcribed yet
            model.message = nil
            do { try transcribeByHand(model) } catch { XCTFail("\(error)"); return }
            guard !model.timelineTranscript.isEmpty else { return }   // a demo without sound has nothing to caption

            var style = CaptionStyle().withSpeakerColors(count: 2)
            style.cleanup.profanity = .mask
            XCTAssertTrue(model.captionsFromTranscript(style: style))
            XCTAssertEqual(model.undoName, "Add captions")
            let beforeRetry = model.project
            XCTAssertFalse(model.captionsFromTranscript(style: style))
            XCTAssertEqual(model.project, beforeRetry)
            XCTAssertTrue(model.message?.contains("already exist") == true)
            model.message = nil
            guard let track = model.project.captionTracks.first else { XCTFail("no captions track"); return }
            XCTAssertTrue(track.clips.contains { $0.title?.text.contains("s***") == true })
            XCTAssertTrue(track.clips.contains { $0.title?.color == CaptionSpeakerStyle.palette[1] })
            XCTAssertEqual(model.project.problems(), [])

            XCTAssertTrue(model.resegmentCaptions(trackID: track.id, style: style.withMode(.singleWord)))
            XCTAssertEqual(model.undoName, "Caption timing")
            let words = model.project.track(track.id)?.clips ?? []
            XCTAssertTrue(words.allSatisfy { ($0.title?.text.split(whereSeparator: \.isWhitespace).count ?? 0) <= 1 })
            XCTAssertEqual(model.project.problems(), [])

            XCTAssertGreaterThan(model.addBleepMarkers(trackID: track.id), 0)
            XCTAssertTrue(model.project.markers.contains { $0.name == "Bleep" && $0.color == .red })
            XCTAssertEqual(model.addBleepMarkers(trackID: track.id), 0)    // not doubled

            let vtt = model.subtitleText(format: .webVTT, track: track.id, speakerVoices: true)
            XCTAssertTrue(vtt.contains("<v Ana>") || vtt.contains("<v Bo>"), vtt)
            XCTAssertFalse(model.subtitleText(format: .webVTT, track: track.id).contains("<v "))

            model.undo()
            model.undo()
            XCTAssertEqual(model.project.track(track.id)?.clips.count, track.clips.count)
        }
    }

    @MainActor
    func testSpeakerExportIsOptInAndMatchesThePreview() throws {
        var project = Project(name: "Interview")
        let words = [
            TranscribedWord(text: "Hello", start: .zero, duration: Time(seconds: 1), speaker: 0),
            TranscribedWord(text: "Hi", start: Time(seconds: 3), duration: Time(seconds: 1), speaker: 63),
            TranscribedWord(text: "End", start: Time(seconds: 6), duration: Time(seconds: 1))
        ]
        let lines = Project.timedCaptionLines(words, frameRate: project.settings.frameRate)
        let id = try project.addCaptions(timed: lines)
        let track = try XCTUnwrap(project.track(id))
        let model = EditorModel(project: project, store: ProjectStore(root: root))
        defer { model.close() }
        XCTAssertTrue(model.hasSubtitleSpeakers(on: track, range: .whole))
        let last = try XCTUnwrap(track.clips.last)
        XCTAssertFalse(model.hasSubtitleSpeakers(on: track, range: .clip(last.id)))
        XCTAssertFalse(model.subtitleText(format: .webVTT, track: id).contains("<v "))
        let generic = model.subtitleText(format: .webVTT, track: id, speakerVoices: true)
        XCTAssertTrue(generic.contains("<v Speaker 1>Hello"), generic)
        XCTAssertTrue(generic.contains("<v Speaker 64>Hi"), generic)
        XCTAssertEqual(generic.components(separatedBy: "<v ").count, 3)

        for name in ["Speaker 1", " Ana & Jo\rLee ", "Ana & Jo\rLee"] {
            try model.transcripts.save(Transcript(mediaID: UUID(), locale: "en-US", words: [], speakers: [name]))
        }
        let first = try XCTUnwrap(track.clips.first)
        let range = ExportRange.clip(first.id)
        let text = model.subtitleText(format: .webVTT, track: id, range: range, speakerVoices: true)
        XCTAssertTrue(text.contains("<v Ana &amp; Jo Lee>Hello"), text)
        XCTAssertFalse(text.contains("Speaker 64"))
        let url = try model.exportSubtitles(format: .webVTT, track: id, range: range, speakerVoices: true)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
        for format in [SubtitleFormat.srt, .plainText] {
            XCTAssertEqual(model.subtitleText(format: format, track: id, speakerVoices: true),
                           model.subtitleText(format: format, track: id))
        }

        try model.transcripts.save(Transcript(mediaID: UUID(), locale: "en-US", words: [], speakers: ["Bo"]))
        XCTAssertEqual(model.captionSpeakerNames[0], "Speaker 1")
        XCTAssertEqual(model.subtitleText(format: .webVTT, track: id, speakerVoices: true), generic)
    }

    func testSpeakerLabels() async throws {
        let model = try await openDemo()
        await MainActor.run {
            defer { model.close() }
            do { try transcribeByHand(model) } catch { XCTFail("\(error)"); return }
            guard let id = model.transcripts.all.keys.first else { return }
            model.assignTranscriptSpeaker(mediaID: id, words: 0...2, speaker: 3)
            let t = model.transcript(of: id)
            XCTAssertEqual(t?.words[0...2].map(\.speaker), [3, 3, 3])
            XCTAssertEqual(t?.speakers.count, 4)
            XCTAssertEqual(model.captionSpeakerNames[0], "Ana")
        }
    }

    func testLanguagesAndTranslation() async throws {
        let languages = EditorModel.captionLanguages()
        XCTAssertEqual(Set(languages.map(\.id)).count, languages.count)
        let model = try await openDemo()
        let status = await model.captionTranslationStatus(from: Locale.Language(identifier: "en"),
                                                          to: Locale.Language(identifier: "fr"))
        if EditorModel.canTranslateCaptions {
            XCTAssertNotEqual(status, .unavailable)
        } else {
            XCTAssertEqual(status, .unavailable)
            let list = await model.captionTranslationLanguages()
            XCTAssertTrue(list.isEmpty)
        }
        await MainActor.run { model.close() }
    }
}
