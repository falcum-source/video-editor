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
