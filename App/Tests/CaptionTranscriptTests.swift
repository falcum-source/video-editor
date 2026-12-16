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

    func testRepeatedSpeedCutsPreserveSpeakerWordsAndOnlyMeasureEachSourceIndexOnce() throws {
        var project = Project(name: "Long interview")
        let item = MediaItem(name: "Interview", kind: .audio, fileName: "talk.wav", duration: t(600), hasAudio: true)
        let guest = MediaItem(name: "Other", kind: .audio, fileName: "room.wav", duration: t(2), hasAudio: true)
        project.media = [item, guest]
        let words = (0..<1_200).map { i in
            TranscriptWord(text: "Speech", start: t(Double(i) * 0.5), duration: t(0.3), speaker: i / 3 % 2)
        }
        let files = [item.id: Transcript(mediaID: item.id, locale: "en", words: words, speakers: ["A", "B"]),
                     guest.id: Transcript(mediaID: guest.id, locale: "en", words: [words[0]])]
        var clips = [Clip(mediaID: guest.id, start: .zero, duration: t(1))]
        var expected = [0]
        for i in 0..<120 {
            let speed = [0.5, 1, 2][i % 3]
            let first = i % 60 * 20
            var clip = Clip(mediaID: item.id, start: t(1 + Double(i) * 5), duration: t(2 / speed),
                            sourceStart: t(Double(first) * 0.5), speed: speed)
            clip.reversed = i % 2 == 1
            clips.append(clip)
            let indices = Array(first..<(first + 4))
            expected += clip.reversed ? Array(indices.reversed()) : indices
        }
        // A word split into three fragments still counts exactly once.
        clips += [0, 1, 2].map { index in
            let offset = Double(index) * 0.1
            return Clip(mediaID: item.id, start: t(601 + offset), duration: t(0.1), sourceStart: t(590 + offset))
        }
        expected.append(1_180)
        project.tracks = [Track(kind: .audio, name: "Interview", clips: clips)]
        let mapped = CaptionTranscript.words(project, files: files)
        XCTAssertEqual(mapped.map(\.index), expected)
        XCTAssertEqual(mapped.map(\.speaker), expected.map { words[$0].speaker })
        let scan = try SpeakerSelection(project: project, files: files)
        XCTAssertEqual(scan.ids, [guest.id, item.id])
        XCTAssertEqual(scan.indices[item.id], Set(expected.dropFirst()).sorted())
        XCTAssertEqual(scan.indices[guest.id], [0])
        XCTAssertTrue(scan.hasSpeaker)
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

    func testStreamSwitchKeepsOneContinuousWordButNotAcrossMutedAudio() throws {
        var (project, media, files) = fixture()
        let track = try XCTUnwrap(project.tracks.firstIndex { $0.kind == .audio })
        let left = Clip(mediaID: media.id, start: .zero, duration: t(2))
        var right = Clip(mediaID: media.id, start: t(2), duration: t(1), sourceStart: t(2))
        right.audioStream = 1
        project.tracks[track].clips = [left, right]
        let saved = CaptionTranscript.words(project, files: files)
        XCTAssertEqual(saved.map(\.range), [TimeRange(start: t(1.8), end: t(2.2))])
        XCTAssertEqual(saved.map(\.speaker), [1])
        XCTAssertEqual(TimelineSpeech.words(project, files: files).count, 2)
        project.tracks[track].clips[1].muted = true
        XCTAssertEqual(CaptionTranscript.words(project, files: files).map(\.range),
                       [TimeRange(start: t(1.8), end: t(2))])
    }

    func testPartialMicUnderFullWordIsNotASecondCaptionInEitherTrackOrder() {
        var (project, media, files) = fixture()
        let whole = Clip(mediaID: media.id, start: .zero, duration: t(3))
        let game = Track(kind: .audio, name: "Game", clips: [whole])
        for mutedIndex in [0, 1] {
            var halves = [Clip(mediaID: media.id, start: .zero, duration: t(2)),
                          Clip(mediaID: media.id, start: t(2), duration: t(1), sourceStart: t(2))]
            for i in halves.indices { halves[i].audioStream = 1 }
            halves[mutedIndex].muted = true
            let mic = Track(kind: .audio, name: "Mic", clips: halves)
            for tracks in [[game, mic], [mic, game]] {
                project.tracks = tracks
                let words = CaptionTranscript.words(project, files: files)
                XCTAssertEqual(words.map(\.clipID), [whole.id])
                XCTAssertEqual(words.map(\.range), [TimeRange(start: t(1.8), end: t(2.2))])
                let lines = Project.timedCaptionLines(Project.captionWords(words), frameRate: .fps30)
                XCTAssertEqual(lines.map(\.text), ["Corrected"])
                XCTAssertEqual(TimelineSpeech.words(project, files: files).count, 2)
            }
        }
    }

    func testOverlappingOffsetRepeatIsNotAContainedCopy() {
        var (project, media, files) = fixture()
        project.tracks = [0.0, 0.1].map { start in
            let clip = Clip(mediaID: media.id, start: t(start), duration: t(3))
            return Track(kind: .audio, name: "Interview", clips: [clip])
        }
        XCTAssertEqual(CaptionTranscript.words(project, files: files).map(\.start), [t(1.8), t(1.9)])
    }

    func testMuteTimelineGapOrSourceJumpBreaksContinuity() throws {
        var (project, media, files) = fixture()
        let track = try XCTUnwrap(project.tracks.firstIndex { $0.kind == .audio })
        let left = Clip(mediaID: media.id, start: .zero, duration: t(2))
        let right = Clip(mediaID: media.id, start: t(2), duration: t(1), sourceStart: t(2))
        var muted = right, delayed = right, jumped = right
        muted.muted = true
        delayed.start = t(3)
        jumped.sourceStart = t(2.5)
        for tail in [muted, delayed, jumped] {
            project.tracks[track].clips = [left, tail]
            XCTAssertEqual(CaptionTranscript.words(project, files: files), TimelineSpeech.words(project, files: files))
        }
    }
}
