import EditorCore
import XCTest
@testable import Editor

final class SpeakerPassageTests: XCTestCase {
    private func recording() -> (Project, Transcript) {
        var project = Project(name: "Two microphones")
        var item = MediaItem(name: "Podcast", kind: .audio, fileName: "podcast.mov",
                             duration: Time(seconds: 4), hasAudio: true)
        item.audioStreams = [MediaAudioStream(index: 0, trackID: 11, channels: 2, name: "Mix"),
                             MediaAudioStream(index: 1, trackID: 22, channels: 1, name: "Microphone")]
        project.media = [item]
        let file = Transcript(mediaID: item.id, locale: "en", words: [
            TranscriptWord(text: "First", start: Time(seconds: 0.125), duration: Time(seconds: 0.5)),
            TranscriptWord(text: "secret", start: Time(seconds: 0.75), duration: Time(seconds: 0.5)),
            TranscriptWord(text: "last", start: Time(seconds: 1.5), duration: Time(seconds: 0.5))
        ])
        return (project, file)
    }

    func testFileSelectionUsesExactSourceWordsAndVerifiedSavedTracks() throws {
        var (p, file) = recording()
        func plan(_ route: [Int]?, _ ids: [Int]) throws -> SpeakerPassage {
            try SpeakerPassage(root: p, project: p, transcript: file, source: file.mediaID, timeline: [],
                               selection: 0...1, saved: route, trackIDs: ids)
        }
        let selected = try plan([1], [11, 22])
        XCTAssertEqual(selected.streams, [1])
        XCTAssertEqual(selected.range, TimeRange(start: file.words[0].start, end: file.words[1].end))
        XCTAssertEqual(try plan([1, 0], [11, 22]).streams, [0, 1])
        XCTAssertThrowsError(try plan(nil, [11, 22])) { error in
            XCTAssertTrue(error.localizedDescription.contains("no saved microphone"))
        }
        for route in [[], [-1], [1, 1], [2]] { XCTAssertThrowsError(try plan(route, [11, 22])) }
        for ids in [[22, 11], [11], [11, 0], [22, 22]] { XCTAssertThrowsError(try plan([1], ids)) }
        p.media[0].audioStreams?.removeLast()
        XCTAssertEqual(try plan(nil, [11]).streams, [0])
        p.media[0].audioStreams = nil
        XCTAssertThrowsError(try plan(nil, [11]))
    }

    func testSoloIsOnePlayOnAnExactSavedRoute() throws {
        var (p, file) = recording()
        let saved = [1, 0]
        let choices = SpeakerPassage.Solo.choices(item: p.media[0], saved: saved)
        XCTAssertEqual(choices.map(\.stream.index), [0, 1])
        let solo = try XCTUnwrap(choices.last)
        func plan(_ route: [Int]? = [0, 1], ids: [Int] = [11, 22],
                  choice: SpeakerPassage.Solo? = nil) throws -> SpeakerPassage {
            try SpeakerPassage(root: p, project: p, transcript: file, source: file.mediaID, timeline: [],
                               selection: 0...1, saved: route, trackIDs: ids, solo: choice)
        }
        let original = try plan()
        XCTAssertEqual(try plan(saved, choice: solo).streams, [1])
        XCTAssertEqual(try plan(choice: solo).range, original.range)
        XCTAssertEqual(try plan(), original)
        for route in [nil, [], [0], [1], [0, 0], [0, 2]] as [[Int]?] {
            XCTAssertTrue(SpeakerPassage.Solo.choices(item: p.media[0], saved: route).isEmpty)
            XCTAssertThrowsError(try plan(route, choice: solo))
        }
        // A different sibling track invalidates the choice even when the
        // selected index and its physical track ID still match.
        XCTAssertThrowsError(try plan(ids: [22, 11], choice: solo))
        p.media[0].audioStreams?[0].trackID = 40
        XCTAssertThrowsError(try plan(ids: [40, 22], choice: solo))
        p.media[0].audioStreams?[0].trackID = 11
        p.media[0].fileName = "other.mov"
        XCTAssertThrowsError(try plan(choice: solo))
        p.media[0].fileName = "podcast.mov"
        file.mediaID = UUID()
        p.media[0].id = file.mediaID
        XCTAssertThrowsError(try plan(choice: solo))
    }

    func testMutedTimelineTrackClipsToSourceTrimAndRejectsMixedSelections() throws {
        var (p, file) = recording()
        let track = try XCTUnwrap(p.tracks.firstIndex { $0.kind == .audio })
        let clip = Clip(mediaID: file.mediaID, start: Time(seconds: 24), duration: Time(seconds: 0.875),
                        sourceStart: Time(seconds: 0.25))
        p.tracks[track].clips = [clip]
        p.tracks[track].muted = true
        let second = p.addTrack(.audio)
        _ = try p.insert(media: file.mediaID, inTrack: second, at: Time(seconds: 24), streams: .merged)
        let words = p.timelineWords([file.mediaID: file])
        let selected = words.filter { $0.clipID == clip.id }
        XCTAssertEqual(selected.count, 2)
        func plan(_ selection: [TimelineWord]) throws -> SpeakerPassage {
            try SpeakerPassage(root: p, project: p, transcript: file, source: nil, timeline: selection,
                               selection: 0...1, saved: [1], trackIDs: [11, 22])
        }
        XCTAssertEqual(try plan(selected).range, clip.sourceRange)
        XCTAssertEqual(try plan(selected).streams, [1])
        XCTAssertThrowsError(try plan(words))
        XCTAssertThrowsError(try plan([selected[0], selected[0]]))
        var skipped = selected
        skipped[1].index = 2
        skipped[1].text = file.words[2].text
        XCTAssertThrowsError(try plan(skipped))
        p.tracks[track].clips[0].reversed = true
        let reversed = p.tracks[track].clips[0].timelineWords(file, trackID: p.tracks[track].id)
        XCTAssertEqual(try plan(reversed).range, clip.sourceRange)
    }

    func testNestedCensoredRecordingCannotBeHeardFromAnAliasOrAcrossAGap() throws {
        var (p, file) = recording()
        let clip = try p.insert(media: file.mediaID, inTrack: p.audioTracks[0].id, at: .zero, streams: .merged)
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let routes = [file.mediaID: [1]]
        let files = [file.mediaID: file]
        let hit = try XCTUnwrap(p.censorHits(files, cleanup: cleanup, sourceStreams: routes).first)
        try p.autoCensor(files, choices: [hit.id: .mute], cleanup: cleanup, pitch: 880, level: 0.4, sourceStreams: routes)
        let nested = try p.nest(clipIDs: [clip.id])
        XCTAssertNotNil(p.clip(nested))
        var alias = p.media[0]
        alias.id = UUID()
        p.media.append(alias)
        file.mediaID = alias.id
        func plan(_ selected: ClosedRange<Int>) throws -> SpeakerPassage {
            try SpeakerPassage(root: p, project: p, transcript: file, source: alias.id, timeline: [],
                               selection: selected, saved: [1], trackIDs: [11, 22])
        }
        for solo in SpeakerPassage.Solo.choices(item: alias, saved: [0, 1]) {
            XCTAssertThrowsError(try SpeakerPassage(root: p, project: p, transcript: file, source: alias.id,
                                                   timeline: [], selection: 1...1, saved: [0, 1],
                                                   trackIDs: [11, 22], solo: solo)) { error in
                guard case SpeakerPassage.Failure.censored = error else { return XCTFail(error.localizedDescription) }
            }
        }
        XCTAssertNoThrow(try plan(0...0))
        XCTAssertThrowsError(try plan(1...1))
        file.words.remove(at: 1)
        XCTAssertThrowsError(try plan(0...1))
    }
}
