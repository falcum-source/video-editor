import EditorCore
import XCTest
@testable import Editor

final class CaptionInputsTests: XCTestCase {
    func testDisabledLinkedRecordingLeavesNeitherSpeechSourcesNorCensorReview() throws {
        var project = Project(name: "Interview")
        let item = MediaItem(name: "Guest", kind: .video, fileName: "guest.mov", duration: Time(seconds: 3),
                             width: 1280, height: 720, frameRate: .fps30, hasAudio: true)
        project.media = [item]
        let picture = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        let sound = try XCTUnwrap(project.linkedSound(of: picture))
        let track = try XCTUnwrap(project.audioTracks.first { $0.clips.contains(sound) })
        let word = TranscriptWord(text: "secret", start: .zero, duration: Time(seconds: 0.4))
        let files = [item.id: Transcript(mediaID: item.id, locale: "en", words: [word])]
        let rules = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let hit = try XCTUnwrap(project.censorHits(files, cleanup: rules).first)
        try project.autoCensor(files, choices: [hit.id: .mute], cleanup: rules, pitch: 440, level: 0.2)
        let revised = CaptionCleanup(profanity: .mask, allowedWords: ["secret"])
        XCTAssertEqual(project.previousCensors(files, cleanup: revised).count, 1)
        try project.setClipEnabled(picture.id, to: false)
        XCTAssertTrue(CaptionInputs.audioSources(in: project).isEmpty)
        XCTAssertFalse(CaptionInputs.canListen(.automatic, in: project))
        XCTAssertFalse(CaptionInputs.canListen(.everything, in: project))
        XCTAssertFalse(CaptionInputs.canListen(.tracks([track.id]), in: project))
        XCTAssertTrue(project.censorHits(files, cleanup: rules).isEmpty)
        XCTAssertTrue(project.previousCensors(files, cleanup: revised).isEmpty)
        var scanned = project
        scanned.media[0].audioStreams = [MediaAudioStream(index: 0)]
        XCTAssertTrue(CaptionInputs.match(scanned, project))
        try project.setClipEnabled(picture.id, to: true)
        XCTAssertFalse(CaptionInputs.match(scanned, project))
        XCTAssertEqual(CaptionInputs.audioSources(in: project).map(\.id), [track.id])
        XCTAssertEqual(project.previousCensors(files, cleanup: revised).count, 1)
    }

    func testListenPickerSkipsDisabledMicOnSharedTrackButAllowsTrackMuteOverride() throws {
        var project = Project(name: "Game")
        var item = MediaItem(name: "Game", kind: .audio, fileName: "game.m4a", duration: Time(seconds: 4))
        let game = MediaAudioStream(index: 0, name: "Game")
        item.audioStreams = [game, MediaAudioStream(index: 1, name: "Mic")]
        project.media = [item]
        let first = Clip(mediaID: item.id, start: .zero, duration: Time(seconds: 1))
        var mic = Clip(mediaID: item.id, start: first.end, duration: Time(seconds: 1))
        mic.audioStream = 1
        mic.isEnabled = false
        let track = Track(kind: .audio, name: "A1", clips: [first, mic], muted: true)
        project.tracks = [track]
        let row = try XCTUnwrap(CaptionInputs.audioSources(in: project).first)
        XCTAssertEqual(row.streams, [game.label])
        XCTAssertFalse(row.looksLikeVoice)
        XCTAssertTrue(CaptionInputs.canListen(.tracks([track.id]), in: project))
        project.tracks[0].clips[0].muted = true
        XCTAssertTrue(CaptionInputs.audioSources(in: project).isEmpty)
        XCTAssertFalse(CaptionInputs.canListen(.tracks([track.id]), in: project))
    }

    func testAutoAndChosenMixVerifyOnlyRoutedRecordingsBeforeListening() throws {
        var project = Project(name: "Interview")
        var item = MediaItem(name: "Interview", kind: .audio, fileName: "take.mov",
                             duration: Time(seconds: 15), hasAudio: true)
        item.audioStreams = [MediaAudioStream(index: 0, trackID: 11, name: "Game"),
                             MediaAudioStream(index: 1, trackID: 22, name: "Mic")]
        project.media = [item]
        try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero)
        let mic = try XCTUnwrap(project.transcribedClips().first { $0.clip.audioStreamIndex == 1 })
        let backup = MediaItem(name: "Other", kind: .audio, fileName: "other.wav",
                               duration: item.duration, hasAudio: true)
        project.media.append(backup)
        let alternate = Track(kind: .audio, name: "Backup",
                              clips: [Clip(mediaID: backup.id, start: .zero, duration: backup.duration)], muted: true)
        project.tracks.append(alternate)
        for choice in [CaptionAudioChoice.automatic, .tracks([mic.trackID]), .everything] {
            let listening = project.captionListening(choice)
            XCTAssertEqual(CaptionInputs.unverifiedRecording(in: listening) {
                $0.matchesAudioTrackIDs([22, 11])
            }?.id, item.id)
            XCTAssertNil(CaptionInputs.unverifiedRecording(in: listening) {
                $0.id == item.id && $0.matchesAudioTrackIDs([11, 22])
            })
        }
        let chosen = project.captionListening(.tracks([alternate.id]))
        XCTAssertNil(CaptionInputs.unverifiedRecording(in: chosen) { $0.id == backup.id })
        XCTAssertEqual(CaptionInputs.unverifiedRecording(in: chosen) { _ in false }?.id, backup.id)
    }

    func testOpeningBinDetailsDuringRecognitionKeepsTheSameRecording() throws {
        var original = Project(name: "Interview")
        let item = MediaItem(name: "Guest", kind: .audio, fileName: "voice.wav",
                             duration: Time(seconds: 10), hasAudio: true)
        original.media = [item, MediaItem(name: "Other", kind: .audio, fileName: "other.wav",
                                          duration: Time(seconds: 3), hasAudio: true)]
        _ = try original.insert(media: item.id, inTrack: original.audioTracks[0].id, at: .zero)
        var filled = original
        filled.media[0].frameRate = .fps60
        filled.media[1].audioStreams = [MediaAudioStream(index: 0)]
        XCTAssertTrue(CaptionInputs.match(filled, original))
        var changed = filled
        changed.media[0].audioStreams = filled.media[1].audioStreams
        XCTAssertFalse(CaptionInputs.match(changed, original))
        XCTAssertTrue(CaptionInputs.match(changed, original, allowingDiscovery: true))
        let reviewed = changed
        changed.media[0].audioStreams = [MediaAudioStream(index: 0, trackID: 9)]
        XCTAssertFalse(CaptionInputs.match(changed, reviewed, allowingDiscovery: true))
        changed = filled
        changed.media[0].fileName = "replacement.wav"
        XCTAssertFalse(CaptionInputs.match(changed, original))
        changed = filled
        changed.masterVolume = 0
        XCTAssertFalse(CaptionInputs.match(changed, original))
        changed = filled
        changed.tracks.removeLast()
        XCTAssertFalse(CaptionInputs.match(changed, original))
    }
}
