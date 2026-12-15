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
