import Foundation
import EditorCore
import XCTest

final class NestedRouteTests: XCTestCase {
    private func paths(in project: Project, stream: Int, at second: Double = 3) -> [MixPath] {
        let p = project.flattenedForPlayback()
        return p.tracks.flatMap { track -> [MixPath] in
            let present = track.clips.contains { clip in
                !p.isCompoundClip(clip) && clip.isEnabled && !clip.muted && p.playsOwnSound(clip)
                    && clip.range.contains(s(second)) && p.audioStreams(of: clip).contains(stream)
            }
            return present ? p.mixPaths(for: track) : []
        }
    }

    private func host(_ p: Project, _ id: UUID) throws -> Track {
        let media = try XCTUnwrap(p.clip(id)?.mediaID)
        return try XCTUnwrap(p.audioTracks.first { $0.clips.contains { $0.mediaID == media } })
    }

    func testPreFaderSendStaysOnItsOwnMicrophoneThroughMuteAndSolo() throws {
        var f = try NestedMixFixture()
        let bus = f.project.addSubmix()
        try f.project.setTrackVolume(f.mic, to: 0)
        try f.project.setSubmixVolume(bus.id, to: 0.5)
        try f.project.addSend(from: f.mic, to: bus.id, level: 0.5, preFader: true)
        try f.project.setMasterVolume(0.75)
        try f.project.nest(clipIDs: [f.target])
        XCTAssertEqual(paths(in: f.project, stream: 0).map(\.gain), [0.75])
        let mic = paths(in: f.project, stream: 1)
        XCTAssertEqual(mic.map(\.gain), [0.1875])
        XCTAssertNotNil(mic.first?.send)
        try f.project.setSubmixSolo(bus.id, true)
        XCTAssertTrue(paths(in: f.project, stream: 0).isEmpty)
        XCTAssertEqual(paths(in: f.project, stream: 1).map(\.gain), [0.1875])
        try f.project.setSubmixMuted(bus.id, true)
        XCTAssertTrue(paths(in: f.project, stream: 1).isEmpty)
        XCTAssertEqual(f.project.problems(), [])
    }

    func testSoloTrackAndSoloBusCoexistWithoutLeakingDryOutput() throws {
        for send in [false, true] {
            var f = try NestedMixFixture()
            let bus = f.project.addSubmix()
            try f.project.setSubmixSolo(bus.id, true)
            try f.project.setTrackSolo(f.game, true)
            if send { try f.project.addSend(from: f.mic, to: bus.id, level: 0.25, preFader: true) }
            else { try f.project.setTrackOutput(f.mic, to: bus.id) }
            let before = paths(in: f.project, stream: 1)
            try f.project.nest(clipIDs: [f.target])
            let after = paths(in: f.project, stream: 1)
            XCTAssertEqual(after.map(\.gain), before.map(\.gain))
            XCTAssertEqual(after.count, 1)
            XCTAssertEqual(after.first?.send != nil, send)
            XCTAssertEqual(paths(in: f.project, stream: 0).map(\.gain), [1])
        }
    }

    func testHostFaderStaysSeparateAndSharedLimiterRunsLastOnce() throws {
        var f = try NestedMixFixture()
        let main = f.project.addSubmix()
        let effects = f.project.addSubmix()
        try f.project.setSubmixVolume(effects.id, to: 2)
        try f.project.setSubmixOutput(effects.id, to: main.id)
        try f.project.setTrackOutput(f.mic, to: main.id)
        let limiter = try f.project.addMixEffect(.limiter, to: .submix(main.id))
        try f.project.setTrackVolume(f.mic, to: 0.75)
        try f.project.setTrackVolume(f.game, to: 0.25)
        let id = try f.project.nest(clipIDs: [f.target])
        let outer = try host(f.project, id)
        try f.project.setTrackVolume(outer.id, to: 0.5)
        try f.project.setTrackOutput(outer.id, to: effects.id)
        for channel in [0, 1] {
            let path = try XCTUnwrap(paths(in: f.project, stream: channel).first)
            XCTAssertEqual(path.gain, channel == 0 ? 0.25 : 0.75)
            XCTAssertEqual(path.stages.suffix(4).compactMap(\.strip),
                           [.track(outer.id), .submix(effects.id), .submix(main.id), .master])
            XCTAssertEqual(path.stages.flatMap(\.effects).map(\.id), [limiter.id])
            XCTAssertEqual(path.stages.filter { $0.metered && $0.strip == .track(outer.id) }.count, 1)
        }
    }

    func testRepeatedAndDuplicatedSequenceOwnTheirFadersAndEffects() throws {
        var f = try NestedMixFixture()
        let lane = MixStrip.track(f.mic)
        try f.project.setMixAutomation([(s(1), 0.25), (s(3), 0.5), (s(5), 1)], parameter: .volume, strip: lane)
        try f.project.setMixAutomation([(s(1), -0.75), (s(5), 0.75)], parameter: .pan, strip: lane)
        let effect = try f.project.addMixEffect(.compressor, to: lane)
        try f.project.setMixEffectKeyframing(true, parameter: "threshold", of: effect.id, in: lane, at: s(1))
        try f.project.setMixEffectParameter("threshold", of: effect.id, in: lane, to: -30, at: s(5))
        let original = f.project.trackMix(f.mic)
        let id = try f.project.nest(clipIDs: [f.target])
        let seq = try XCTUnwrap(f.project.clip(id)?.mediaID)
        let duplicate = try f.project.duplicateSequence(seq)
        let repeated = try f.project.insert(media: duplicate, inTrack: f.video, at: s(6))
        try f.project.setSpeed(repeated.id, 2)
        let reopened = try ProjectFile.decode(ProjectFile.encode(f.project))
        let first = try XCTUnwrap(paths(in: reopened, stream: 1).first?.stages.first)
        let next = try XCTUnwrap(paths(in: reopened, stream: 1, at: 6.5).first?.stages.first)
        XCTAssertEqual(first.gainKeyframes, original.volumeKeyframes)
        XCTAssertEqual(first.panKeyframes, original.panKeyframes)
        XCTAssertEqual(first.effects.first?.parameters, original.effects.first?.parameters)
        XCTAssertNotEqual(first.effects.first?.id, effect.id)
        XCTAssertNotEqual(first.effects.first?.id, next.effects.first?.id)
        XCTAssertEqual(next.gainKeyframes.map(\.time), [s(5.5), s(6.5), s(7.5)])
        XCTAssertEqual(next.panKeyframes.map(\.time), [s(5.5), s(7.5)])
        XCTAssertEqual(next.effects.first?.parameters["threshold"]?.keyframes.map(\.time), [s(5.5), s(7.5)])
        XCTAssertEqual(reopened.trackMix(f.mic), original)
        XCTAssertEqual(reopened.problems(), [])
    }
}
