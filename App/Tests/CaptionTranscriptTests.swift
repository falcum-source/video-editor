import EditorCore
import XCTest
@testable import Editor

final class CaptionTranscriptTests: XCTestCase {
    private func t(_ seconds: Double) -> Time { Time(seconds: seconds) }

    private func fixture() -> (Project, MediaItem, [UUID: Transcript]) {
        var project = Project(name: "Interview")
        project.settings.frameRate = .fps30
        var media = MediaItem(name: "Interview", kind: .video, fileName: "clip.mov", duration: t(4),
                              width: 1280, height: 720, frameRate: .fps30, hasAudio: true)
        media.audioStreams = [MediaAudioStream(index: 0, name: "Game"), MediaAudioStream(index: 1, name: "Mic")]
        project.media = [media]
        let words = [TranscriptWord(text: "Corrected", start: t(1.8), duration: t(0.4), confidence: 0.83, speaker: 1),
                     TranscriptWord(text: "End.", start: t(3.994), duration: t(0.006), speaker: 0)]
        return (project, media, [media.id: Transcript(mediaID: media.id, locale: "en", words: words, speakers: ["A", "B"])])
    }

    func testCutsDoNotRepeatShortenOrLoseWordsOnLinkedStreams() throws {
        for cuts in [[2.0], [1.9], [1.9, 2.067]] {
            for separate in [true, false] {
                var (project, media, files) = fixture()
                let track = project.videoTracks[0].id
                let first = try project.insert(media: media.id, inTrack: track, at: .zero,
                                               streams: separate ? .separate : .merged)
                var id = first.id
                for cut in cuts { id = try project.split(id, at: t(cut)).right }
                let words = CaptionTranscript.words(project, files: files)
                XCTAssertEqual(words.map(\.text), ["Corrected", "End."])
                XCTAssertEqual(words.map(\.speaker), [1, 0])
                XCTAssertEqual(words.first?.confidence, 0.83)
                XCTAssertEqual(words.first?.range, TimeRange(start: t(1.8), end: t(2.2)))
                let rate = project.settings.frameRate
                let lines = Project.timedCaptionLines(Project.captionWords(words), frameRate: rate)
                let fitted = CaptionTimelineBounds.fit(lines, duration: project.duration, rate: rate)
                try CaptionTimelineBounds.add(fitted, style: CaptionStyle(), to: &project)
                XCTAssertEqual(project.duration, t(4))
                XCTAssertEqual(project.captionTracks.first?.clips.last?.end, t(4))
                XCTAssertEqual(project.captionTracks.first?.clips.last?.title?.text, "End.")
            }
        }
    }

    func testRepeatedReversedPlacementsRemainSeparate() throws {
        var (project, media, files) = fixture()
        let track = project.videoTracks[0].id
        for start in [0.0, 4.0] {
            let clip = try project.insert(media: media.id, inTrack: track, at: t(start), streams: .separate)
            _ = try project.setReversed(clip.id, true)
            _ = try project.split(clip.id, at: t(start + 2))
        }
        let words = CaptionTranscript.words(project, files: files)
        XCTAssertEqual(words.map(\.text), ["End.", "Corrected", "End.", "Corrected"])
        XCTAssertEqual(words.map(\.start), [.zero, t(1.8), t(4), t(5.8)])
    }

    func testWordEndpointsFollowDifferentPlaybackSpeeds() throws {
        var (project, media, files) = fixture()
        let track = try XCTUnwrap(project.tracks.firstIndex { $0.kind == .audio })
        let fast = Clip(mediaID: media.id, start: t(4), duration: t(1), speed: 2)
        let slow = Clip(mediaID: media.id, start: t(5), duration: t(2), sourceStart: t(2), speed: 0.5)
        project.tracks[track].clips = [fast, slow]
        let words = CaptionTranscript.words(project, files: files)
        XCTAssertEqual(words.map(\.range), [TimeRange(start: t(4.9), end: t(5.4))])
    }

    func testMuteTimelineGapOrSourceJumpBreaksContinuity() throws {
        var (project, media, files) = fixture()
        let track = try XCTUnwrap(project.tracks.firstIndex { $0.kind == .audio })
        let left = Clip(mediaID: media.id, start: .zero, duration: t(2))
        let right = Clip(mediaID: media.id, start: t(2), duration: t(1), sourceStart: t(2))
        var muted = right, delayed = right, jumped = right, switched = right
        muted.muted = true
        delayed.start = t(3)
        jumped.sourceStart = t(2.5)
        switched.audioStream = 1
        for tail in [muted, delayed, jumped, switched] {
            project.tracks[track].clips = [left, tail]
            XCTAssertEqual(CaptionTranscript.words(project, files: files), TimelineSpeech.words(project, files: files))
        }
    }
}
