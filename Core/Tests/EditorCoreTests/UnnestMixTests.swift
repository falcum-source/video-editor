import EditorCore
import Foundation
import XCTest

final class UnnestMixTests: XCTestCase {
    private func split() throws -> (Project, UUID) {
        var f = try NestedMixFixture()
        try f.project.setTrackVolume(f.game, to: 0.25)
        try f.project.setTrackVolume(f.mic, to: 0.75)
        let nested = try f.project.nest(clipIDs: [f.target])
        return (f.project, nested)
    }

    private func sounds(_ p: Project, at second: Double) -> [String] {
        let flat = p.flattenedForPlayback()
        let time = s(second)
        var heard = [String]()
        for track in flat.tracks {
            for clip in track.clips where !clip.muted && clip.isEnabled && clip.range.contains(time)
                && !flat.isCompoundClip(clip) && flat.playsOwnSound(clip) {
                for path in flat.mixPaths(for: track) {
                    let gain = path.stages.reduce(clip.volume) {
                        $0 * Animatable(value: $1.gain, keyframes: $1.gainKeyframes).value(at: time)
                    }
                    guard gain > 0 else { continue }
                    for stream in flat.audioStreams(of: clip) {
                        heard.append("\(stream) \(path.send == nil ? "dry" : "send") \(gain)")
                    }
                }
            }
        }
        return heard.sorted()
    }

    /// Require success as well as equality. Refusing every placement
    /// would also hide a regression in the state of the returned channels.
    private func check(_ project: Project, _ id: UUID, file: StaticString = #filePath, line: UInt = #line) throws {
        var copy = project
        let ids = try copy.unnest(id)
        XCTAssertFalse(ids.isEmpty, file: file, line: line)
        XCTAssertNil(copy.clip(id), file: file, line: line)
        let reopened = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(copy))
        for t in [1.0, 2.1, 3.0, 3.75, 5.0, 6.1, 7.0, 7.75] {
            XCTAssertEqual(sounds(reopened, at: t), sounds(project, at: t), "t=\(t)", file: file, line: line)
        }
        XCTAssertEqual(reopened.problems(), [], file: file, line: line)
    }

    func testMicChangesInSequenceStayOnTheRightStreamOnEveryPlacement() throws {
        for edit in ["mute", "solo", "send", "automation"] {
            var (p, id) = try split()
            let seq = try XCTUnwrap(p.clip(id)?.mediaID)
            var inner = try XCTUnwrap(p.focused(on: seq))
            let mic = inner.audioTracks[1].id
            switch edit {
            case "mute": try inner.setTrackMuted(mic, true)
            case "solo": try inner.setTrackSolo(inner.audioTracks[0].id, true)
            case "send":
                let direct = inner.addSubmix(), aux = inner.addSubmix()
                try inner.setTrackOutput(mic, to: direct.id)
                try inner.setSubmixMuted(direct.id, true)
                try inner.addSend(from: mic, to: aux.id, level: 0.25, preFader: true)
            default:
                try inner.setMixAutomation([(.zero, 0), (s(1.5), 0), (s(2), 1)],
                                           parameter: .volume, strip: .track(mic))
            }
            p.absorb(inner)
            let lane = p.addTrack(.audio)
            let repeatID = try p.insert(media: seq, inTrack: lane, at: s(6)).id
            XCTAssertEqual(sounds(p, at: 7), edit == "send" ? ["0 dry 0.25", "1 send 0.25"] : ["0 dry 0.25"])
            try check(p, id)
            try check(p, repeatID)
        }
    }

    func testMutedLaneCannotBeReopenedByALockOrAnotherClip() throws {
        for locked in [true, false] {
            var f = try NestedMixFixture()
            try f.project.setTrackMuted(f.mic, true)
            let id = try f.project.nest(clipIDs: [f.target])
            if locked {
                let b = try XCTUnwrap(f.project.tracks.firstIndex { $0.id == f.mic })
                f.project.tracks[b].locked = true
            } else {
                let other = try XCTUnwrap(f.project.media.first { $0.kind == .audio })
                let occupied = try f.project.insert(media: other.id, inTrack: f.mic, at: s(2))
                try f.project.setClipEnabled(occupied.id, to: false)
            }
            XCTAssertEqual(sounds(f.project, at: 3), ["0 dry 1.0"])
            try check(f.project, id)
            try f.project.setClipEnabled(id, to: false)
            try check(f.project, id)
        }
    }

    func testPictureCannotFillASeparateMicrophonesTrimmedGap() throws {
        for lead in [true, false] {
            var (p, id) = try split()
            let picture = try XCTUnwrap(p.clip(id))
            let sound = try XCTUnwrap(p.linkedSound(of: picture))
            try p.trimEdgeAlone(sound.id, atStart: lead, to: s(lead ? 2.5 : 3.5))
            XCTAssertEqual(sounds(p, at: lead ? 2.1 : 3.75), [])
            try check(p, id)
            try check(p, sound.id)
            try p.unnest(id)
            try check(p, sound.id)
        }
    }

    func testAnAudioOnlyPlacementKeepsTheUnpairedCamerasSoundAndHidesItsPicture() throws {
        var f = try NestedMixFixture(ownSound: true)
        let first = try f.project.nest(clipIDs: [f.target])
        let seq = try XCTUnwrap(f.project.clip(first)?.mediaID)
        let second = try f.project.insert(media: seq, inTrack: f.mic, at: s(6))
        try f.project.setTrackVolume(f.mic, to: 0.75)
        XCTAssertFalse(sounds(f.project, at: 7).isEmpty)
        try check(f.project, second.id)
        let restored = try f.project.unnest(second.id)
        let lane = try XCTUnwrap(f.project.videoTracks.first { $0.clips.contains { restored.contains($0.id) } })
        XCTAssertTrue(lane.hidden)
    }

    func testTwoIndependentEffectChainsLeaveTheOriginalUntouched() throws {
        var (p, id) = try split()
        let seq = try XCTUnwrap(p.clip(id)?.mediaID)
        let host = try XCTUnwrap(p.audioTracks.first { $0.clips.contains { $0.mediaID == seq } })
        var inside = try XCTUnwrap(p.focused(on: seq))
        try inside.addMixEffect(.compressor, to: .track(inside.audioTracks[1].id))
        p.absorb(inside)
        try p.addMixEffect(.limiter, to: .track(host.id))
        let before = p
        XCTAssertThrowsError(try p.unnest(id)) { XCTAssertTrue($0 is NestedMixConflict) }
        XCTAssertEqual(p, before)
        XCTAssertEqual(p.problems(), [])
    }

    func testOneNTSCFrameKeepsTheVisibleAngleAndTheHiddenMicrophoneSeparate() throws {
        var p = Project(name: "Room mic")
        p.settings.frameRate = .ntsc30
        let frame = p.settings.frameRate.time(ofFrame: 1)
        let mic = MediaItem(name: "Mic", kind: .video, fileName: "mic.mov", duration: frame, hasAudio: true)
        let angle = MediaItem(name: "Picture", kind: .video, fileName: "angle.mov", duration: frame)
        p.media = [mic, angle]
        p.tracks[0].hidden = true
        let v = p.addTrack(.video)
        let sound = try p.insert(media: mic.id, inTrack: p.videoTracks[0].id, at: frame, linkSound: false)
        let visible = try p.insert(media: angle.id, inTrack: v, at: frame)
        let id = try p.nest(clipIDs: [sound.id, visible.id])
        let layers = RenderPlan.videoSegments(p).first { $0.range.contains(frame) }?.layers
        XCTAssertEqual(layers?.first?.nested?.map(\.clip.mediaID), [angle.id])
        XCTAssertEqual(sounds(p, at: frame.seconds), ["0 dry 1.0"])
        try p.unnest(id)
        let flat = RenderPlan.videoSegments(p).first { $0.range.contains(frame) }?.layers
        XCTAssertEqual(flat?.map(\.clip.mediaID), [angle.id])
        XCTAssertEqual(sounds(p, at: frame.seconds), ["0 dry 1.0"])
        XCTAssertEqual(sounds(p, at: (frame + frame).seconds), [])
        XCTAssertEqual(p.problems(), [])
    }
}
