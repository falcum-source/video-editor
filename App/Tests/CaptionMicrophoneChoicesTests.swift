import EditorCore
import XCTest
@testable import Editor

final class CaptionMicrophoneChoicesTests: XCTestCase {
    private func recording() -> MediaItem {
        var item = MediaItem(name: "Interview", kind: .audio, fileName: "Interview.mov",
                             duration: Time(seconds: 4), hasAudio: true)
        item.audioStreams = [MediaAudioStream(index: 0, trackID: 1, name: "Host mic"),
                             MediaAudioStream(index: 1, trackID: 2, name: "Guest mic")]
        return item
    }

    func testSplitTracksAppearOnceAndSingleStreamMediaIsOmitted() throws {
        var project = Project(name: "Interview")
        let interview = recording()
        let music = MediaItem(name: "Song", kind: .audio, fileName: "Song.m4a",
                              duration: Time(seconds: 4), hasAudio: true)
        project.media = [interview, music]
        let audio = project.audioTracks[0].id
        try project.insert(media: interview.id, inTrack: audio, at: .zero)
        try project.insert(media: music.id, inTrack: audio, at: Time(seconds: 4))
        XCTAssertEqual(project.transcribedClips().count, 3)
        XCTAssertEqual(CaptionMicrophoneChoices.recordings(in: project), [interview])
    }

    func testLegacyStreamCheckOnlyWaitsForTimelineRecordings() throws {
        var project = Project(name: "Legacy")
        let interview = recording()
        var old = interview
        old.audioStreams = nil
        project.media = [old, recording()]
        try project.insert(media: old.id, inTrack: project.audioTracks[0].id, at: .zero)
        XCTAssertEqual(CaptionMicrophoneChoices.pending(in: project), [old])
        project.media[0] = interview
        XCTAssertTrue(CaptionMicrophoneChoices.pending(in: project).isEmpty)
    }

    func testCannotRemoveLastMicAndSavedWordsIgnorePreviousSelection() {
        let interview = recording()
        var project = Project(name: "Podcast")
        project.media = [interview]
        var choices = CaptionMicrophoneChoices()
        choices.toggle(1, for: interview, automatic: [0, 1])
        choices.toggle(0, for: interview, automatic: [0, 1])
        XCTAssertEqual(choices.selection(interview), [0])
        XCTAssertEqual(choices.resolved(in: project, missing: [interview.id]), [interview.id: [0]])
        XCTAssertEqual(choices.resolved(in: project, missing: []), [:])
        choices.reset(interview.id)
        XCTAssertEqual(choices.resolved(in: project, missing: [interview.id]), [:])
    }

    func testReviewDistinguishesAutomaticFromExplicitConsentForTheSameStereoTrack() throws {
        var item = recording()
        item.audioStreams?[0].channels = 2
        var project = Project(name: "Podcast")
        project.media = [item]
        var choices = CaptionMicrophoneChoices()
        let automatic: Set<Int> = [0]
        let reviewed = try XCTUnwrap(choices.resolved(in: project, missing: [item.id]))
        choices.toggle(1, for: item, automatic: automatic)
        choices.toggle(1, for: item, automatic: automatic)
        let current = try XCTUnwrap(choices.resolved(in: project, missing: [item.id]))
        XCTAssertEqual(reviewed[item.id] ?? automatic, current[item.id])
        XCTAssertNotEqual(reviewed, current)
        choices.reset(item.id)
        XCTAssertEqual(reviewed, choices.resolved(in: project, missing: [item.id]))
    }

    func testRelinkDoesNotRedirectMicSelection() {
        let interview = recording()
        var project = Project(name: "Podcast")
        project.media = [interview]
        var choices = CaptionMicrophoneChoices()
        choices.toggle(0, for: interview, automatic: [0, 1])
        project.media[0].fileName = "Replacement.mov"
        XCTAssertNil(choices.resolved(in: project, missing: [interview.id]))
        project.media[0] = interview
        project.media[0].audioStreams?[1].trackID = 5
        XCTAssertNil(choices.resolved(in: project, missing: [interview.id]))
    }

    func testStereoOptInUsesTheSavedTrackInsteadOfAnOldPickerChoice() throws {
        var item = recording()
        item.audioStreams?[0].channels = 2
        item.audioStreams?[1].channels = 2
        let picked = try XCTUnwrap(CaptionStereoInput(item, hasTranscript: false, saved: nil,
                                                         selection: [1], automatic: [0, 1]))
        XCTAssertEqual(picked.stream.index, 1)
        let saved = try XCTUnwrap(CaptionStereoInput(item, hasTranscript: true, saved: [0],
                                                       selection: [1], automatic: [0, 1]))
        XCTAssertEqual(saved.stream.index, 0)
        XCTAssertNotEqual(saved, picked)
        XCTAssertNil(CaptionStereoInput(item, hasTranscript: true, saved: [0, 1],
                                        selection: [1], automatic: [0]))
        XCTAssertNil(CaptionStereoInput(item, hasTranscript: true, saved: [0, 0],
                                        selection: nil, automatic: [0]))
        XCTAssertNil(CaptionStereoInput(item, hasTranscript: true, saved: nil,
                                        selection: [0], automatic: [0, 1]))
    }

    func testStereoChoiceRequiresOneKnownStereoStreamAndDoesNotFollowRelinks() throws {
        var item = recording()
        item.audioStreams = [MediaAudioStream(index: 0, trackID: 99, channels: 2)]
        func input(_ source: MediaItem) -> CaptionStereoInput? {
            CaptionStereoInput(source, hasTranscript: false, saved: nil, selection: nil, automatic: [0])
        }
        let eligible = try XCTUnwrap(input(item))
        var choices: Set<CaptionStereoInput> = [eligible]
        XCTAssertEqual(choices.map(\.id), [item.id])
        item.fileName = "Different.mov"
        choices.formIntersection([try XCTUnwrap(input(item))])
        XCTAssertTrue(choices.isEmpty)
        for count in [0, 1, 6] {
            item.audioStreams?[0].channels = count
            XCTAssertNil(input(item))
        }
        item.audioStreams?[0].channels = 2
        item.audioStreams?[0].trackID = 0
        XCTAssertNil(input(item))
    }
}
