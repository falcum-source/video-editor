import EditorCore
import XCTest
@testable import Editor

final class TranscriptRequestTests: XCTestCase {
    private let file = MediaItem(name: "Host", kind: .audio, fileName: "Interview.mov",
                                 duration: Time(seconds: 6), hasAudio: true)
    private let locale = Locale(identifier: "nl-BE")

    private func timeline() throws -> Project {
        var project = Project(name: "Interview")
        project.media = [file]
        try project.insert(media: file.id, inTrack: project.audioTracks[0].id, at: .zero)
        return project
    }

    func testPrivacyCanOnlyTightenAfterTranscribeIsTapped() throws {
        let project = try timeline()
        let local = TranscriptRequest(source: file.id, locale: locale, localOnly: true,
                                      project: project, files: [:], streams: { _ in nil })
        XCTAssertTrue(local.requiresDevice(file.id, currentPreference: false))
        let allowed = TranscriptRequest(source: nil, locale: locale, localOnly: false,
                                        project: project, files: [:], streams: { _ in nil })
        XCTAssertTrue(allowed.requiresDevice(file.id, currentPreference: true))
        XCTAssertFalse(allowed.requiresDevice(file.id, currentPreference: false))
        XCTAssertEqual(allowed.ids, [file.id])
        XCTAssertEqual(allowed.locale, locale)
    }

    func testSavedRoutesRequireLocalRecognitionAndProtectCorrections() throws {
        let project = try timeline()
        var saved = Transcript(mediaID: file.id, locale: "nl-BE", words: [
            TranscriptWord(text: "Dag", start: .zero, duration: Time(seconds: 1))
        ])
        let request = TranscriptRequest(source: file.id, locale: locale, localOnly: false,
                                        project: project, files: [file.id: saved], streams: { _ in [0] })
        XCTAssertTrue(request.replacesWords)
        XCTAssertTrue(request.requiresDevice(file.id, currentPreference: false))
        XCTAssertTrue(request.matches(file.id, in: project, transcript: saved, streams: [0]))
        XCTAssertFalse(request.matches(file.id, in: project, transcript: saved, streams: [1]))
        saved.words[0].text = "Hallo"
        XCTAssertFalse(request.matches(file.id, in: project, transcript: saved, streams: [0]))
    }

    func testUnresolvedGapWouldEraseCorrectedSpeechButNotAnExistingPause() throws {
        let project = try timeline()
        let saved = Transcript(mediaID: file.id, locale: "nl-BE", words: [
            TranscriptWord(text: "Dag", start: .zero, duration: Time(seconds: 0.3)),
            TranscriptWord(text: "Eva", start: Time(seconds: 4), duration: Time(seconds: 0.4), speaker: 0)
        ])
        let request = TranscriptRequest(source: file.id, locale: locale, localOnly: true,
                                        project: project, files: [file.id: saved], streams: { _ in [1] })
        let pause = TimeRange(start: Time(seconds: 1), end: Time(seconds: 4))
        let missed = TimeRange(start: Time(seconds: 4), end: Time(seconds: 6))
        XCTAssertNil(request.missedSavedWord(file.id, gaps: []))
        XCTAssertNil(request.missedSavedWord(file.id, gaps: [pause]))
        XCTAssertEqual(request.missedSavedWord(file.id, gaps: [pause, missed]), Time(seconds: 4))
        let fresh = TranscriptRequest(source: file.id, locale: locale, localOnly: true,
                                      project: project, files: [:], streams: { _ in nil })
        XCTAssertNil(fresh.missedSavedWord(file.id, gaps: [pause, missed]))
    }

    func testQuietGapCanDropSavedSpeechWithoutTriggeringTheAudioDetector() throws {
        let project = try timeline()
        func word(_ text: String, _ time: Double) -> TranscriptWord {
            TranscriptWord(text: text, start: Time(seconds: time), duration: Time(seconds: 0.3))
        }
        let opening = word("Welcome", 0.1), closing = word("Thanks", 5.6)
        let saved = Transcript(mediaID: file.id, locale: "en", words: [opening, word("Eva", 2.4), closing])
        let request = TranscriptRequest(source: file.id, locale: locale, localOnly: true,
                                        project: project, files: [file.id: saved], streams: { _ in nil })
        func loss(_ words: [TranscriptWord]) -> Time? {
            request.quietLoss(in: Transcript(mediaID: file.id, locale: "en", words: words))
        }
        XCTAssertNil(request.missedSavedWord(file.id, gaps: []))
        XCTAssertEqual(loss([opening, closing]), Time(seconds: 2.4))
        XCTAssertEqual(loss([closing]), opening.start)
        XCTAssertEqual(loss([opening]), Time(seconds: 2.4))
        XCTAssertNil(loss([opening, word("Ava", 2.6), closing]))
        let pause = Transcript(mediaID: file.id, locale: "en", words: [opening, closing])
        let unchanged = TranscriptRequest(source: file.id, locale: locale, localOnly: true,
                                          project: project, files: [file.id: pause], streams: { _ in nil })
        let jitter = Transcript(mediaID: file.id, locale: "en", words: [word("Welcome", 0), word("Thanks", 5.8)])
        XCTAssertNil(unchanged.quietLoss(in: jitter))
        XCTAssertNil(TranscriptRequest(source: file.id, locale: locale, localOnly: true,
                                       project: project, files: [:], streams: { _ in nil }).quietLoss(in: pause))
    }

    func testRelinkOrTimelineChangesAfterPermissionStopTheRequest() throws {
        var project = try timeline()
        let request = TranscriptRequest(source: nil, locale: locale, localOnly: false,
                                        project: project, files: [:], streams: { _ in nil })
        XCTAssertFalse(request.replacesWords)
        project.media[0].audioStreams = [MediaAudioStream(index: 0)]
        XCTAssertTrue(request.matches(file.id, in: project, transcript: nil, streams: nil))
        project.media[0].fileName = "Guest.mov"
        XCTAssertFalse(request.matches(file.id, in: project, transcript: nil, streams: nil))
        project.media[0] = file
        let track = try XCTUnwrap(project.tracks.firstIndex { $0.kind == .audio })
        project.tracks[track].clips.removeAll()
        XCTAssertFalse(request.matches(file.id, in: project, transcript: nil, streams: nil))
    }
}
