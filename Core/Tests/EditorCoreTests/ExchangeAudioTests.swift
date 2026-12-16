import XCTest
@testable import EditorCore

final class ExchangeAudioTests: XCTestCase {
    private let formats: [ExchangeFormat] = [.fcpxml, .xmeml]
    private let rate = FrameRate.ntsc30

    private func sample(_ widths: [Int] = [1, 2], _ layout: AudioStreamLayout = .separate) throws -> Project {
        var p = Project(name: "Two microphones")
        p.settings.frameRate = rate
        var take = MediaItem(name: "Take", kind: .video, fileName: "camera.mov",
                             duration: rate.time(ofFrame: 120), width: 1280, height: 720, frameRate: rate, hasAudio: true)
        // Persistent file IDs are not XML indexes. Only the real recording can
        // supply them, and the first track need not have the lowest ID.
        take.audioStreams = widths.enumerated().map { MediaAudioStream(index: $0.offset, trackID: 13 - 4 * $0.offset,
                                                                      channels: $0.element) }
        p.media = [take]
        _ = try p.insert(media: take.id, inTrack: p.videoTracks[0].id, at: .zero, streams: layout)
        return p
    }

    private func read(_ output: ExchangeExport, replacing: (String) -> String = { $0 }) throws -> ImportedProject {
        try ProjectImporter.importProject(data: Data(replacing(output.text).utf8), fileName: output.fileName)
    }

    func testDifferentSourcesAreNotStereoChannelDuplicatesAndRelinkSuppliesTrackIDs() throws {
        for widths in [[1, 1], [1, 2], [2, 2], [2, 1, 2]] {
            let original = try sample(widths)
            for format in formats {
                let output = ExchangeExporter.export(original, format: format)
                var back = try read(output).project
                let clips = back.audioTracks.flatMap(\.clips)
                XCTAssertEqual(clips.map(\.audioStreamIndex), Array(widths.indices), format.rawValue)
                XCTAssertEqual(back.media.first?.audioStreams?.map(\.channels), widths)
                XCTAssertEqual(back.media.first?.audioStreams?.map(\.trackID), Array(repeating: 0, count: widths.count))
                XCTAssertTrue(try XCTUnwrap(back.videoTracks.first?.clips.first).muted)
                let id = try XCTUnwrap(back.media.first?.id)
                try back.relink(id, to: original.media[0])
                let item = try XCTUnwrap(back.mediaItem(id))
                XCTAssertEqual(clips.compactMap { item.audioStream($0.audioStreamIndex)?.trackID },
                               widths.indices.map { 13 - 4 * $0 })
                XCTAssertEqual(back.problems(), [])
            }
        }
    }

    func testOnlySecondMicAndIndependentTiming() throws {
        var original = try sample([2, 1])
        let audio = original.tracks.indices.filter { original.tracks[$0].kind == .audio }
        original.tracks[audio[0]].clips = []
        original.tracks[audio[1]].clips[0].start = rate.time(ofFrame: 7)
        original.tracks[audio[1]].clips[0].sourceStart = rate.time(ofFrame: 9)
        original.tracks[audio[1]].clips[0].duration = rate.time(ofFrame: 90)
        original.tracks[audio[1]].clips[0].volume = 0.5
        let expected = original.tracks[audio[1]].clips[0]
        for format in formats {
            let output = ExchangeExporter.export(original, format: format)
            let back = try read(output).project
            XCTAssertEqual(back.audioTracks.flatMap(\.clips).count, 1)
            let sound = try XCTUnwrap(back.audioTracks.first?.clips.first)
            XCTAssertEqual(sound.audioStreamIndex, 1)
            XCTAssertEqual(sound.sourceStart, expected.sourceStart)
            XCTAssertEqual(sound.start, expected.start)
            XCTAssertEqual(sound.duration, expected.duration)
            XCTAssertEqual(sound.volume, expected.volume, accuracy: 0.001)
            XCTAssertEqual(back.problems(), [])
            if format == .fcpxml {
                XCTAssertTrue(output.text.contains("audioSources=\"2\" audioChannels=\"3\""))
                XCTAssertTrue(output.text.contains("srcCh=\"1,2\" active=\"0\""))
                XCTAssertTrue(output.text.contains("srcCh=\"3\" active=\"1\""))
            } else {
                XCTAssertTrue(output.text.contains("<trackindex>2</trackindex>"))
            }
        }
    }

    func testMergedSoundUsesAllComponentsOrParallelPremiereClips() throws {
        let p = try sample([2, 1], .merged)
        for format in formats {
            let output = ExchangeExporter.export(p, format: format)
            let back = try read(output).project
            let clips = back.audioTracks.flatMap(\.clips)
            if format == .fcpxml {
                XCTAssertEqual(clips.map(\.audioStream), [Clip.allAudioStreams])
            } else {
                XCTAssertEqual(clips.map(\.audioStreamIndex), [0, 1])
                XCTAssertTrue(output.warnings.contains { $0.contains("separate tracks") })
            }
            XCTAssertEqual(clips.flatMap { back.audioStreams(of: $0) }, [0, 1])
            XCTAssertEqual(back.duration, p.duration)
            XCTAssertEqual(back.problems(), [])
        }
    }

    func testMutedAndDisabledMicrophonesDoNotReturnAsPictureAudio() throws {
        for state in 0...2 {
            var original = try sample()
            let first = try XCTUnwrap(original.tracks.firstIndex { $0.kind == .audio })
            if state == 0 { original.tracks[first].clips[0].muted = true }
            if state == 1 { original.tracks[first].clips[0].isEnabled = false }
            if state == 2 { original.tracks[first].muted = true }
            for format in formats {
                let back = try read(ExchangeExporter.export(original, format: format)).project
                let audible = back.audioTracks.filter { !$0.muted }.flatMap(\.clips).filter { !$0.muted && $0.isEnabled }
                XCTAssertEqual(audible.map(\.audioStreamIndex), [1], "\(format), state \(state)")
                XCTAssertTrue(try XCTUnwrap(back.videoTracks.first?.clips.first).muted)
            }
        }
    }

    func testUnsupportedRoutesDoNotSubstituteTheFirstMic() throws {
        var p = try sample()
        let first = try XCTUnwrap(p.tracks.firstIndex { $0.kind == .audio })
        p.tracks[first].clips = []
        for format in formats {
            let output = ExchangeExporter.export(p, format: format)
            let imported = try read(output) {
                format == .fcpxml
                    ? $0.replacingOccurrences(of: "srcCh=\"2,3\"", with: "srcCh=\"1,3\"")
                    : $0.replacingOccurrences(of: "<trackindex>2</trackindex>", with: "<trackindex>999</trackindex>")
            }
            XCTAssertTrue(imported.warnings.contains { $0.contains("muted") })
            XCTAssertTrue(try XCTUnwrap(imported.project.audioTracks.first?.clips.first).muted)
        }
    }

    func testLegacyStereoAndPremiereAndFinalCutSamplesRemainSingleSource() throws {
        let samples = [(ImportTests.fcpxml, "Holiday.fcpxml"), (ImportTests.xmeml, "Premiere.xml")]
        for (text, name) in samples {
            let back = try ProjectImporter.importProject(data: Data(text.utf8), fileName: name).project
            XCTAssertEqual(back.audioTracks.count, 1)
            XCTAssertTrue(back.media.allSatisfy { $0.audioStreamCount <= 1 })
            XCTAssertTrue(back.audioTracks.flatMap(\.clips).allSatisfy { $0.audioStream == nil })
            XCTAssertEqual(back.problems(), [])
        }
        var legacy = try sample([2])
        legacy.media[0].audioStreams = nil
        for format in formats {
            let back = try read(ExchangeExporter.export(legacy, format: format)).project
            XCTAssertEqual(back.media.first?.audioStreamCount, 1)
            XCTAssertEqual(back.problems(), [])
        }
    }

    func testSingleMonoSourceStaysMono() throws {
        let p = try sample([1])
        for format in formats {
            let output = ExchangeExporter.export(p, format: format)
            let back = try read(output).project
            XCTAssertEqual(back.media.first?.audioStreams?.map(\.channels), [1])
            if format == .xmeml { XCTAssertTrue(output.text.contains("premiereTrackType=\"Mono\"")) }
        }
    }

    func testRepeatingAnExplicitSourceKeepsBothMixes() throws {
        var p = try sample()
        let i = try XCTUnwrap(p.tracks.firstIndex { $0.kind == .audio })
        p.tracks[i].clips[0].audioStream = 1
        p.tracks[i].clips[0].volume = 0.25
        for format in formats {
            let clips = try read(ExchangeExporter.export(p, format: format)).project.audioTracks.flatMap(\.clips)
            XCTAssertEqual(clips.map(\.audioStreamIndex), [1, 1])
            XCTAssertEqual(try XCTUnwrap(clips.map(\.volume).min()), 0.25, accuracy: 0.001)
            XCTAssertEqual(try XCTUnwrap(clips.map(\.volume).max()), 1, accuracy: 0.001)
        }
    }

    func testEmbeddedCameraAudioKeepsTheTrackMixEvenInsideASequence() throws {
        for nested in [false, true] {
            for (mute, gain) in [(true, 1.0), (false, 0), (false, 0.5)] {
                var p = try sample([1, 1])
                p.tracks.removeAll { $0.kind == .audio }
                let i = try XCTUnwrap(p.tracks.firstIndex { $0.kind == .video })
                p.tracks[i].clips[0].muted = false
                p.tracks[i].clips[0].linkID = nil
                p.tracks[i].clips[0].audioStream = 1
                p.tracks[i].clips[0].keyframes.volume = [
                    Keyframe(time: .zero, value: 0.4), Keyframe(time: rate.time(ofFrame: 60), value: 0.8)
                ]
                if nested { try p.nest(clipIDs: [p.tracks[i].clips[0].id], name: "Interview") }
                if nested {
                    let inside = try XCTUnwrap(p.nested[0].tracks.firstIndex { $0.kind == .video })
                    p.nested[0].tracks[inside].muted = mute
                    p.nested[0].tracks[inside].volume = gain
                    p.nested[0].tracks[inside].pan = -0.5
                } else {
                    try p.setTrackMuted(p.tracks[i].id, mute)
                    try p.setTrackVolume(p.tracks[i].id, to: gain)
                    try p.setTrackPan(p.tracks[i].id, to: -0.5)
                }
                XCTAssertEqual(p.problems(), [])
                for format in formats {
                    let output = ExchangeExporter.export(p, format: format)
                    let back = try read(output).project
                    let tracks = nested ? try XCTUnwrap(back.nested.first).tracks : back.tracks
                    let audible = tracks.filter { !$0.muted }.flatMap(\.clips).filter { $0.isEnabled && !$0.muted }
                    let label = "\(format) nested \(nested) mute \(mute) level \(gain)"
                    XCTAssertEqual(back.problems(), [], label)
                    if mute || (gain == 0 && format == .fcpxml) {
                        XCTAssertTrue(audible.isEmpty, label)
                    } else {
                        XCTAssertTrue(output.warnings.contains { $0.contains("Track pan") }, label)
                        XCTAssertEqual(audible.map(\.audioStreamIndex), [1], label)
                        let audio = try XCTUnwrap(audible.first)
                        XCTAssertEqual(audio.volume, gain, accuracy: 0.0001, label)
                        let keys = audio.keyframes.volume
                        XCTAssertEqual(keys.count, 2, label)
                        XCTAssertEqual(try XCTUnwrap(keys.first).value, 0.4 * gain, accuracy: 0.0001, label)
                        XCTAssertEqual(try XCTUnwrap(keys.last).value, 0.8 * gain, accuracy: 0.0001, label)
                    }
                }
            }
        }
    }

    func testSparseFinalCutChannelIsSafeOnlyWithOneChannelPerSource() throws {
        var p = try sample([1, 1])
        let first = try XCTUnwrap(p.tracks.firstIndex { $0.kind == .audio })
        p.tracks[first].clips = []
        let output = ExchangeExporter.export(p, format: .fcpxml)
        func sparse(_ text: String) -> String {
            text.replacingOccurrences(of: "<audio-channel-source srcCh=\"1\" active=\"0\" enabled=\"0\"/>", with: "")
        }
        let mono = try read(output, replacing: sparse)
        let clip = try XCTUnwrap(mono.project.audioTracks.first?.clips.first)
        XCTAssertEqual(clip.audioStreamIndex, 1)
        XCTAssertFalse(clip.muted)
        let stereo = try read(output) { sparse($0).replacingOccurrences(of: "audioSources=\"2\"", with: "audioSources=\"1\"") }
        XCTAssertTrue(try XCTUnwrap(stereo.project.audioTracks.first?.clips.first).muted)
        XCTAssertTrue(stereo.warnings.contains { $0.contains("muted") })
    }

    func testNestedMicrophoneRouting() throws {
        var p = try sample()
        try p.nest(clipIDs: p.tracks.flatMap(\.clips).map(\.id), name: "Interviews")
        for format in formats {
            let back = try read(ExchangeExporter.export(p, format: format)).project
            let nested = try XCTUnwrap(back.nested.first)
            let inside = try XCTUnwrap(back.focused(on: nested.id))
            XCTAssertEqual(inside.audioTracks.flatMap(\.clips).map(\.audioStreamIndex), [0, 1])
            XCTAssertEqual(back.problems(), [])
        }
    }

    func testDisabledPictureDoesNotDropIndependentLiveMics() throws {
        var p = try sample()
        let v = try XCTUnwrap(p.tracks.firstIndex { $0.kind == .video })
        p.tracks[v].clips[0].isEnabled = false
        for format in formats {
            let output = ExchangeExporter.export(p, format: format)
            let back = try read(output).project
            XCTAssertEqual(back.audioTracks.flatMap(\.clips).map(\.audioStreamIndex), [0, 1])
            XCTAssertTrue(back.videoTracks.flatMap(\.clips).isEmpty)
        }
    }

    func testMediaWithOneRemainingSourceNeverReplacesTheMissingMic() throws {
        var p = try sample()
        let first = try XCTUnwrap(p.tracks.firstIndex { $0.kind == .audio })
        p.tracks[first].clips = []
        p.media[0].audioStreams = [MediaAudioStream(index: 0, channels: 1)]
        for format in formats {
            let output = ExchangeExporter.export(p, format: format)
            let back = try read(output).project
            XCTAssertTrue(output.warnings.contains { $0.contains("Unavailable microphone") })
            XCTAssertTrue(try XCTUnwrap(back.videoTracks.first?.clips.first).muted)
            XCTAssertTrue(back.audioTracks.flatMap(\.clips).allSatisfy(\.muted))
        }
    }
}
