import XCTest
@testable import EditorCore

final class ExchangeMixerTests: XCTestCase {
    private let formats: [ExchangeFormat] = [.xmeml, .fcpxml]
    private func time(_ frame: Int64) -> Time { FrameRate.ntsc30.time(ofFrame: frame) }

    private func recording(own: Bool = false, copies: Int = 1) throws -> Project {
        var p = Project(name: "Interview")
        p.settings.frameRate = .ntsc30
        var item = MediaItem(name: "Live", kind: .video, fileName: "show.mov", duration: time(90),
                             frameRate: .ntsc30, hasAudio: true)
        item.audioStreams = [.init(index: 0, trackID: 11, channels: 2), .init(index: 1, trackID: 22, channels: 1)]
        p.media = [item]
        for _ in 0..<copies {
            try p.insert(media: item.id, inTrack: p.videoTracks[0].id, at: p.duration, linkSound: !own, streams: .separate)
        }
        return p
    }

    private func check(_ project: Project, _ expected: [Int: Double], at frame: Int64 = 45,
                       warning: String? = nil, file: StaticString = #filePath, line: UInt = #line) throws {
        for format in formats {
            let out = ExchangeExporter.export(project, format: format)
            let back = try ProjectImporter.importProject(data: out.data, fileName: out.fileName).project
            XCTAssertTrue(back.problems().isEmpty, file: file, line: line)
            let flat = back.flattenedForPlayback()
            let when = time(frame)
            var heard: [Int: Double] = [:]
            for track in flat.tracks {
                for clip in track.clips where !clip.muted && clip.isEnabled && clip.range.contains(when)
                    && !flat.isCompoundClip(clip) && flat.playsOwnSound(clip) {
                    for path in flat.mixPaths(for: track) {
                        let gain = path.gain * clip.volume(at: when)
                        if gain > 0 {
                            for index in flat.audioStreams(of: clip) { heard[index, default: 0] += gain }
                        }
                    }
                }
            }
            XCTAssertEqual(Set(heard.keys), Set(expected.keys), format.rawValue, file: file, line: line)
            for (mic, level) in expected {
                XCTAssertEqual(heard[mic] ?? 0, level, accuracy: 0.00005, format.rawValue, file: file, line: line)
            }
            if let warning {
                XCTAssertTrue(out.warnings.contains { $0.contains(warning) }, "\(format) \(out.warnings)", file: file, line: line)
            }
        }
    }

    func testSoloAndMutedStemNeverRestoreTheOtherMicrophone() throws {
        var p = try recording()
        let host = p.audioTracks[0].id, mic = p.audioTracks[1].id
        let bus = p.addSubmix(), stem = p.addSubmix()
        try p.setTrackOutput(mic, to: bus.id)
        try p.setSubmixOutput(bus.id, to: stem.id)
        try p.setTrackSolo(host, true)
        try check(p, [0: 1], warning: "silenced by the mixer")
        try p.setTrackSolo(host, false)
        try p.setSubmixSolo(stem.id, true)
        try check(p, [1: 1])
        try p.setSubmixMuted(stem.id, true)
        try check(p, [:])
        try p.setSubmixSolo(stem.id, false)
        try check(p, [0: 1])
        try p.setMasterVolume(0)
        try check(p, [:])
        let edl = ExchangeExporter.export(p, format: .edl)
        XCTAssertFalse(edl.text.contains(" A "))
        XCTAssertFalse(edl.text.contains(" A2 "))
        XCTAssertTrue(edl.warnings.contains { $0.contains("EDL omits silent audio") })
    }

    func testAudibleSendSurvivesSilentDryOutputAndTrackMuteStillWins() throws {
        for own in [true, false] {
            var p = try recording(own: own)
            let lane = own ? p.videoTracks[0].id : p.audioTracks[1].id
            let dry = p.addSubmix(), send = p.addSubmix()
            try p.setTrackOutput(lane, to: dry.id)
            try p.setSubmixMuted(dry.id, true)
            try p.setSubmixVolume(send.id, to: 0.5)
            try p.setMasterVolume(0.5)
            try p.setTrackVolume(lane, to: 0)
            try p.addSend(from: lane, to: send.id, level: 0.5)
            try check(p, own ? [:] : [0: 0.5])
            try p.addSend(from: lane, to: send.id, level: 0.25, preFader: true)
            try check(p, [0: own ? 0.0625 : 0.5, 1: 0.0625], warning: "Sends")
            try p.setTrackMuted(lane, true)
            try check(p, own ? [:] : [0: 0.5])
        }
    }

    func testParallelPathsUseOneDryCopyAndExplainMixerLimitations() throws {
        var p = try recording()
        let mic = p.audioTracks[1].id
        let aux = p.addSubmix()
        try p.addSend(from: mic, to: aux.id, level: 0.5)
        try p.addMixEffect(.enhanceVoice, to: .submix(aux.id))
        try p.setTrackVolume(mic, to: 0.5)
        try check(p, [0: 1, 1: 0.5], warning: "one audible path")
        try p.setSubmixSolo(aux.id, true)
        try check(p, [1: 0.25], warning: "Mixer effects")
    }

    func testTrackBusAndMasterAutomationAreRestrictedToTheCurrentCut() throws {
        var original = try recording(copies: 3)
        let mic = original.audioTracks[1].id
        let bus = original.addSubmix()
        try original.setTrackOutput(mic, to: bus.id)
        for strip in [MixStrip.track(mic), .submix(bus.id), .master] {
            var p = original
            if strip == .master { try p.setMasterVolume(0) }
            if strip == .track(mic) { try p.setTrackVolume(mic, to: 0) }
            if strip == .submix(bus.id) { try p.setSubmixVolume(bus.id, to: 0) }
            try p.setMixAutomation([(time(0), 0.5)], parameter: .volume, strip: strip)
            try check(p, [0: strip == .master ? 0.5 : 1, 1: 0.5])
            try p.setMixAutomation([(time(0), 0), (time(90), 0), (time(150), 1), (time(180), 1)],
                                   parameter: .volume, strip: strip)
            try check(p, strip == .master ? [:] : [0: 1], at: 45)
            try check(p, [0: strip == .master ? 0.5 : 1, 1: 0.5], at: 120)
            try check(p, [0: 1, 1: 1], at: 225)
            let track = try XCTUnwrap(p.tracks.firstIndex { $0.id == mic })
            p.tracks[track].clips[1].keyframes.volume = [Keyframe(time: .zero, value: 1), Keyframe(time: time(45), value: 0.25)]
            try check(p, [0: strip == .master ? 0.5 : 1], at: 120, warning: "automation can’t transfer")
        }
    }

    func testCompoundAppliesOnlyItsOwnSoloAndTheHostMasterOnce() throws {
        var p = try recording()
        let id = try p.nest(clipIDs: [p.videoTracks[0].clips[0].id])
        let partner = try XCTUnwrap(p.linkedSound(of: XCTUnwrap(p.clip(id))))
        let host = try XCTUnwrap(p.audioTracks.first { $0.clips.contains(partner) })
        try p.setTrackSolo(host.id, true)
        try p.setMasterVolume(0.5)
        try check(p, [0: 0.5, 1: 0.5])
        let inner = try XCTUnwrap(p.nested[0].tracks.lastIndex { $0.kind == .audio })
        p.nested[0].tracks[inner].solo = true
        try check(p, [1: 0.5])
        let bus = p.addSubmix()
        try p.setTrackOutput(host.id, to: bus.id)
        try p.setSubmixMuted(bus.id, true)
        try check(p, [:])
    }

    func testAnInteriorMuteStaysSilentBetweenTheTwoAudibleFades() throws {
        var p = try recording()
        let mic = p.audioTracks[1].id
        let keyframes = [(time(0), 1.0), (time(30), 0.0), (time(60), 0.0), (time(90), 1.0)]
        try p.setMixAutomation(keyframes, parameter: .volume, strip: .track(mic))
        try check(p, [0: 1, 1: 0.5], at: 15)
        try check(p, [0: 1], at: 45)
        try check(p, [0: 1, 1: 0.5], at: 75)
        let out = ExchangeExporter.export(p, format: .fcpxml)
        let back = try ProjectImporter.importProject(data: out.data, fileName: out.fileName).project
        let pieces = back.audioTracks.flatMap(\.clips).filter { $0.audioStreamIndex == 1 }.sorted { $0.start < $1.start }
        XCTAssertEqual(pieces.map(\.start), [.zero, time(60)])
        XCTAssertEqual(pieces.map(\.sourceStart), [.zero, time(60)])
        XCTAssertEqual(pieces.map(\.duration), [time(30), time(30)])
        XCTAssertEqual(p.audioTracks[1].clips.count, 1)
        let edl = ExchangeExporter.export(p, format: .edl)
        XCTAssertTrue(edl.warnings.contains { $0.contains("automation can’t transfer") })
        XCTAssertFalse(edl.text.contains(" A2 "))
    }

    func testFractionalSourceKeysCannotReopenOneFrameOfAMicrophoneMute() throws {
        var p = try recording()
        try p.setSpeed(p.videoTracks[0].clips[0].id, 0.5)
        let mic = p.audioTracks[1].id
        let pass = [(time(0), 1.0), (time(17), 0.0), (time(19), 0.0), (time(21), 1.0)]
        try p.setMixAutomation(pass, parameter: .volume, strip: .track(mic))
        let premiere = ExchangeExporter.export(p, format: .xmeml)
        XCTAssertTrue(premiere.warnings.contains { $0.contains("automation can’t transfer") })
        let imported = try ProjectImporter.importProject(data: premiere.data, fileName: premiere.fileName)
        XCTAssertEqual(imported.project.audioTracks.flatMap(\.clips).map(\.audioStreamIndex), [0])
        let finalCut = ExchangeExporter.export(p, format: .fcpxml)
        let back = try ProjectImporter.importProject(data: finalCut.data, fileName: finalCut.fileName)
        let pieces = back.project.audioTracks.flatMap(\.clips).filter { $0.audioStreamIndex == 1 }
        XCTAssertEqual(pieces.count, 2)
        XCTAssertFalse(pieces.contains { $0.range.contains(time(17)) || $0.range.contains(time(18)) })
        XCTAssertTrue(pieces.contains { $0.range.contains(time(21)) })
    }
}
