import Foundation
import EditorCore
import XCTest

/// A middle clip with unrelated material either side. Each source stream
/// contributes on every live mixer path, including pre-fader sends.
private struct NestedMixFixture {
    struct Voice: Hashable {
        let stream: Int
        let gain: Double
        let pan: Double
        let send: UUID?
        let effects: [UUID]
        let automation: [Keyframe]
    }

    var project: Project
    let video: UUID
    let game: UUID
    let mic: UUID
    let target: UUID

    init(ownSound: Bool = false) throws {
        var p = Project(name: "Pair")
        var recording = MediaItem(name: "Game", kind: .video, fileName: "match.mov",
                                  duration: Time(seconds: 2), hasAudio: true)
        recording.audioStreams = [.init(index: 0, trackID: 11), .init(index: 1, trackID: 22)]
        let other = MediaItem(name: "Other", kind: .audio, fileName: "other.wav",
                              duration: Time(seconds: 2), hasAudio: true)
        p.media = [recording, other]
        let v = p.videoTracks[0].id
        let clips = try [0, 2, 4].map { time in
            try p.insert(media: recording.id, inTrack: v, at: Time(seconds: Double(time)),
                         linkSound: !ownSound, streams: .separate)
        }
        while p.audioTracks.count < 2 { p.addTrack(.audio) }
        // Leave the middle empty on unrelated audio tracks so the nest
        // can choose one as its sound host without moving those clips.
        for lane in p.audioTracks where lane.clips.isEmpty {
            try p.insert(media: other.id, inTrack: lane.id, at: .zero)
            try p.insert(media: other.id, inTrack: lane.id, at: Time(seconds: 4))
        }
        project = p
        target = clips[1].id
        video = v
        game = p.audioTracks[0].id
        mic = p.audioTracks[1].id
    }

    static func voices(_ p: Project, at second: Double) -> [Voice] {
        let flat = p.flattenedForPlayback()
        let when = Time(seconds: second)
        var heard = [Voice]()
        for track in flat.tracks {
            for c in track.clips where c.isEnabled && !c.muted && c.range.contains(when)
                && !flat.isCompoundClip(c) && flat.playsOwnSound(c) {
                for stream in flat.audioStreams(of: c) {
                    for path in flat.mixPaths(for: track) {
                        heard.append(Voice(stream: stream, gain: c.volume * path.gain,
                                           pan: path.stages[0].pan, send: path.send,
                                           effects: path.stages.flatMap { $0.effects.map(\.id) },
                                           automation: path.stages[0].gainKeyframes))
                    }
                }
            }
        }
        return heard
    }

    func compare(_ label: String, file: StaticString = #filePath, line: UInt = #line) throws {
        var nested = project
        _ = try nested.nest(clipIDs: [target])
        for time in [1.0, 3.0, 5.0] {
            XCTAssertEqual(Self.voices(nested, at: time), Self.voices(project, at: time),
                           "\(label) at \(time)", file: file, line: line)
        }
        XCTAssertEqual(nested.problems(), [], file: file, line: line)
    }
}

/// An unpaired picture should retain its own lane and mixer.
final class NestedOwnAudioMixTests: XCTestCase {
    func testZeroVideoFaderStaysSilent() throws {
        var f = try NestedMixFixture(ownSound: true)
        try f.project.setTrackVolume(f.video, to: 0)
        try f.compare("Muted by its fader")
    }

    func testUnpairedAudioRetainsItsMix() throws {
        var f = try NestedMixFixture(ownSound: true)
        try f.project.setTrackVolume(f.video, to: 0.25)
        try f.project.setTrackPan(f.video, to: -0.75)
        let bus = f.project.addSubmix()
        try f.project.addSend(from: f.video, to: bus.id, level: 0.5)
        try f.compare("Fader, pan and send")
    }

    func testSoloOnPictureOrUnrelatedSoundLaneDoesNotChangeTheMix() throws {
        for video in [true, false] {
            var f = try NestedMixFixture(ownSound: true)
            try f.project.setTrackSolo(video ? f.video : f.game, true)
            try f.compare(video ? "V1 solo" : "A1 solo")
        }
        var muted = try NestedMixFixture(ownSound: true)
        try muted.project.setTrackMuted(muted.game, true)
        try muted.compare("Unrelated A1 muted")
    }
}

final class NestedSplitMixTests: XCTestCase {
    func testReturningToRenamedLanesKeepsEachMicrophoneLevelAndPan() throws {
        var f = try NestedMixFixture()
        try f.project.setTrackVolume(f.game, to: 0.25)
        try f.project.setTrackPan(f.game, to: 0.4)
        try f.project.setTrackVolume(f.mic, to: 0)
        let original = NestedMixFixture.voices(f.project, at: 3)
        XCTAssertEqual(original.map(\.stream), [0])
        let nested = try f.project.nest(clipIDs: [f.target])
        XCTAssertEqual(NestedMixFixture.voices(f.project, at: 3), original)
        for i in f.project.tracks.indices { f.project.tracks[i].name = "Channel" }
        let data = try JSONEncoder().encode(f.project)
        var reopened = try JSONDecoder().decode(Project.self, from: data)
        try reopened.unnest(nested)
        XCTAssertEqual(NestedMixFixture.voices(reopened, at: 3), original)
        XCTAssertEqual(reopened.problems(), [])
    }

    func testMixedVideoAndSoundHaveIndependentControlsWithNoDoubleAttenuation() throws {
        var f = try NestedMixFixture(ownSound: true)
        let camera = try XCTUnwrap(f.project.clip(f.target))
        let media = try XCTUnwrap(f.project.audioTracks[0].clips.first).mediaID
        let field = try f.project.insert(media: media, inTrack: f.game, at: camera.start)
        try f.project.setTrackVolume(f.video, to: 0)
        try f.project.setTrackVolume(f.game, to: 0.35)
        let before = NestedMixFixture.voices(f.project, at: 3)
        XCTAssertEqual(before.map(\.gain), [0.35])
        let id = try f.project.nest(clipIDs: [camera.id, field.id])
        XCTAssertEqual(NestedMixFixture.voices(f.project, at: 3), before)
        let repeated = try f.project.nest(clipIDs: [id])
        XCTAssertEqual(NestedMixFixture.voices(f.project, at: 3), before)
        _ = try f.project.unnest(repeated)
        XCTAssertEqual(NestedMixFixture.voices(f.project, at: 3), before)
        XCTAssertEqual(f.project.problems(), [])
    }

    func testIndependentMicFadersSurviveNesting() throws {
        for mic in [0.0, 0.75] {
            var f = try NestedMixFixture()
            try f.project.setTrackVolume(f.game, to: 0.25)
            try f.project.setTrackVolume(f.mic, to: mic)
            try f.compare("A1 at 0.25, A2 at \(mic)")
        }
    }

    func testSoloSurvivesWhenTheOtherSiblingIsMutedOrUnmuted() throws {
        for game in [false, true] {
            for mute in [false, true] {
                var f = try NestedMixFixture()
                try f.project.setTrackSolo(game ? f.game : f.mic, true)
                try f.project.setTrackMuted(game ? f.mic : f.game, mute)
                try f.compare("Solo on \(game ? "game" : "mic"), other muted \(mute)")
            }
        }
    }

    func testSoloInsideTheOpenSequenceMatchesMain() throws {
        var f = try NestedMixFixture()
        let id = try f.project.nest(clipIDs: [f.target])
        let seq = try XCTUnwrap(f.project.clip(id)).mediaID
        var opened = try XCTUnwrap(f.project.focused(on: seq))
        try opened.setTrackSolo(opened.audioTracks[1].id, true)
        f.project.absorb(opened)
        let expected = NestedMixFixture.voices(opened, at: 1)
        XCTAssertEqual(expected.map(\.stream), [1])
        XCTAssertEqual(NestedMixFixture.voices(f.project, at: 3), expected)
    }
}

final class NestedInstanceIsolationTests: XCTestCase {
    func testRepeatedHostKeepsOtherClipsAndItsOwnMuteState() throws {
        for own in [false, true] {
            var f = try NestedMixFixture(ownSound: own)
            let first = try f.project.nest(clipIDs: [f.target])
            let seq = try XCTUnwrap(f.project.clip(first)).mediaID
            let second = try f.project.insert(media: seq, inTrack: f.video, at: Time(seconds: 6), linkSound: !own)
            try f.project.setTrackVolume(own ? f.video : f.game, to: 0.5)
            let before = [1.0, 5.0, 7.0].map { NestedMixFixture.voices(f.project, at: $0) }
            XCTAssertEqual(NestedMixFixture.voices(f.project, at: 3), before[2])
            try f.project.setClipEnabled(first, to: false)
            XCTAssertTrue(NestedMixFixture.voices(f.project, at: 3).isEmpty)
            XCTAssertEqual([1.0, 5.0, 7.0].map { NestedMixFixture.voices(f.project, at: $0) }, before)
            try f.project.setClipEnabled(second.id, to: false)
            XCTAssertTrue(NestedMixFixture.voices(f.project, at: 7).isEmpty)
            XCTAssertEqual(f.project.problems(), [])
        }
    }

    func testUnpairedOriginalAndPairedRepeatRespectTheirDifferentFaders() throws {
        var f = try NestedMixFixture(ownSound: true)
        let first = try f.project.nest(clipIDs: [f.target])
        let seq = try XCTUnwrap(f.project.clip(first)).mediaID
        let second = try f.project.insert(media: seq, inTrack: f.video, at: Time(seconds: 6))
        try f.project.setTrackVolume(f.game, to: 0.5)
        try f.project.setTrackVolume(f.video, to: 0.75)
        XCTAssertEqual(NestedMixFixture.voices(f.project, at: 3).map(\.gain), [0.75, 0.75])
        XCTAssertEqual(NestedMixFixture.voices(f.project, at: 7).map(\.gain), [0.5, 0.5])
        try f.project.setClipEnabled(second.id, to: false)
        XCTAssertEqual(NestedMixFixture.voices(f.project, at: 3).map(\.gain), [0.75, 0.75])
        XCTAssertTrue(NestedMixFixture.voices(f.project, at: 7).isEmpty)
    }
}
