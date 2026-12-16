import EditorCore
import XCTest
@testable import Editor

/// Check the same flattened sound inputs used by CaptionAudioGuard and
/// CompositionBuilder, without requesting speech permission or a network.
final class CaptionNestedRoutingTests: XCTestCase {
    private func camera(_ name: String) -> MediaItem {
        MediaItem(name: name, kind: .video, fileName: name + ".mov", duration: Time(seconds: 4),
                  width: 320, height: 240, frameRate: .fps30, hasAudio: true)
    }

    private func inputs(_ project: Project, _ choice: CaptionAudioChoice = .everything) -> [(UUID, Clip)] {
        let mix = CaptionInputs.speechMix(project.captionListening(choice))
        var heard: [(UUID, Clip)] = []
        ExportSources.visit(mix, range: TimeRange(start: .zero, duration: project.duration),
                            video: false, audio: true) { item, clip, _, _ in
            heard.append((item.id, clip))
        }
        return heard
    }

    func testChoosingAnotherMicNeverPicksUpNestedPicturesEvenWithTwoLevelsOfCuts() throws {
        for standalone in [false, true] {
            var project = Project(name: "Recordings")
            let video = camera("Private")
            let guest = MediaItem(name: "Guest", kind: .audio, fileName: "guest.wav",
                                  duration: video.duration, hasAudio: true)
            project.media = [video, guest]
            let id: UUID
            if standalone {
                let clip = Clip(mediaID: video.id, start: .zero, duration: video.duration)
                project.tracks = [Track(kind: .video, name: "Own audio", clips: [clip])]
                id = clip.id
            } else {
                id = try project.insert(media: video.id, inTrack: project.videoTracks[0].id, at: .zero).id
            }
            let inner = try project.nest(clipIDs: [id])
            let outer = try project.nest(clipIDs: [inner])
            try project.split(outer, at: Time(seconds: 2))
            let mic = project.addTrack(.audio)
            try project.insert(media: guest.id, inTrack: mic, at: .zero)
            XCTAssertEqual(project.problems(), [])
            let host = try XCTUnwrap(project.transcribedClips().first { $0.clip.mediaID != guest.id }?.trackID)
            let snapshot = project
            XCTAssertEqual(inputs(project, .tracks([mic])).map(\.0), [guest.id])
            let selected = inputs(project, .tracks([host]))
            XCTAssertEqual(selected.map(\.0), [video.id, video.id])
            XCTAssertEqual(selected.map { $0.1.start }.sorted(), [.zero, Time(seconds: 2)])
            XCTAssertEqual(selected.map { $0.1.sourceStart }.sorted(), [.zero, Time(seconds: 2)])
            for choice in [CaptionAudioChoice.everything, .automatic, .tracks([mic, host])] {
                let heard = inputs(project, choice)
                XCTAssertEqual(heard.count, 3)
                XCTAssertEqual(heard.filter { $0.0 == guest.id }.count, 1)
                XCTAssertEqual(heard.filter { $0.0 == video.id }.count, 2)
            }
            XCTAssertEqual(project, snapshot)
        }
    }

    func testMutedAndDisabledInnerMicrophonesNeverFallBackToCameraAudio() throws {
        var project = Project(name: "Gameplay")
        var video = camera("Stream")
        video.audioStreams = [MediaAudioStream(index: 0, name: "Game"), MediaAudioStream(index: 1, name: "Mic")]
        project.media = [video]
        let picture = try project.insert(media: video.id, inTrack: project.videoTracks[0].id, at: .zero, streams: .separate)
        _ = try project.nest(clipIDs: [picture.id])
        let game = try XCTUnwrap(project.nested[0].tracks.firstIndex { $0.kind == .audio && $0.clips.first?.audioStreamIndex == 0 })
        let mic = try XCTUnwrap(project.nested[0].tracks.firstIndex { $0.kind == .audio && $0.clips.first?.audioStreamIndex == 1 })
        project.nested[0].tracks[mic].solo = true
        XCTAssertEqual(inputs(project).map { $0.1.audioStreamIndex }, [1])
        project.nested[0].tracks[mic].solo = false
        project.nested[0].tracks[game].muted = true
        XCTAssertEqual(inputs(project).map { $0.1.audioStreamIndex }, [1])
        project.nested[0].tracks[mic].clips[0].isEnabled = false
        XCTAssertTrue(inputs(project).isEmpty)
        XCTAssertTrue(inputs(project, .automatic).isEmpty)
    }

    func testChangingCameraKeepsTheChosenMicUntilAudioFollowsVideo() throws {
        var project = Project(name: "Two cameras")
        let first = camera("Red"), second = camera("Blue")
        project.media = [first, second]
        let seq = try project.createMulticam(media: [first.id, second.id], sync: .start)
        let clip = try project.insert(media: seq, inTrack: project.videoTracks[0].id, at: .zero)
        _ = try project.switchAngle(clip.id, to: 1, at: Time(seconds: 2))
        XCTAssertEqual(inputs(project).map(\.0), [first.id, first.id])
        try project.setMulticamAudio(seq, angle: 0, followsVideo: true)
        let heard = inputs(project).sorted { $0.1.start < $1.1.start }
        XCTAssertEqual(heard.map(\.0), [first.id, second.id])
        XCTAssertEqual(heard.map { $0.1.start }, [.zero, Time(seconds: 2)])
    }
}
