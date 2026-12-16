import XCTest
@testable import EditorCore

final class FinalCutAudioImportTests: XCTestCase {
    private let disabled = #"<audio-channel-source srcCh="1" enabled="0"/>"#
    private let second = #"<audio-channel-source srcCh="2"/>"#

    private func read(_ body: String, layout: String = #"audioSources="2" audioChannels="2""#,
                      timecode: String = "0s", frame: String = "1/30s", extra: String = "") throws -> ImportedProject {
        let xml = """
        <fcpxml version="1.10">
          <resources>
            <format id="r1" frameDuration="\(frame)" width="1920" height="1080"/>
            <asset id="r2" name="Take" start="\(timecode)" duration="10s" hasAudio="1" \(layout)>
              <media-rep kind="original-media" src="Media/reel.wav"/>
            </asset>
          \(extra)
          </resources>
          <library><event name="Event"><project name="Demo">
            <sequence format="r1" duration="10s"><spine>\(body)</spine></sequence>
          </project></event></library>
        </fcpxml>
        """
        return try ProjectImporter.importProject(data: Data(xml.utf8), fileName: "Demo.fcpxml")
    }

    private func checkMuted(_ result: ImportedProject, file: StaticString = #filePath, line: UInt = #line) throws {
        let sound = try XCTUnwrap(result.project.audioTracks.first?.clips.first, file: file, line: line)
        XCTAssertTrue(sound.muted, file: file, line: line)
        XCTAssertTrue(result.warnings.contains { $0.contains("muted") }, file: file, line: line)
    }

    func testBareAndWrappedAudioSelectTheSecondMonoSource() throws {
        let piece = #"<audio ref="r2" srcID="2" srcCh="2" duration="1s"/>"#
        for body in [piece, "<clip duration=\"1s\">" + piece + disabled + second + "</clip>"] {
            let result = try read(body)
            let sound = try XCTUnwrap(result.project.audioTracks.first?.clips.first)
            XCTAssertFalse(sound.muted)
            XCTAssertEqual(sound.audioStreamIndex, 1)
            XCTAssertEqual(result.project.media.first?.audioStreams?.map(\.channels), [1, 1])
            XCTAssertTrue(result.warnings.isEmpty)
        }
        try checkMuted(read(#"<audio ref="r2" duration="1s"/>"#))
        try checkMuted(read(#"<audio ref="r2" srcID="9" srcCh="2" duration="1s"/>"#))
        let first = #"<audio ref="r2" srcCh="1" duration="1s"/>"#
        try checkMuted(read("<clip duration=\"1s\">" + first + disabled + second + "</clip>"))
    }

    func testMissingMetadataCannotRedirectChannelTwoToAnEntireStereoTrack() throws {
        let body = "<asset-clip ref=\"r2\" duration=\"1s\">" + second + "</asset-clip>"
        for layout in ["", #"audioSources="1""#, #"audioChannels="2""#] {
            try checkMuted(read(body, layout: layout))
        }
        for (channels, count) in [("1", 1), ("1,2", 2)] {
            let piece = "<audio ref=\"r2\" srcCh=\"\(channels)\" duration=\"1s\"/>"
            let result = try read(piece, layout: "audioSources=\"1\" audioChannels=\"\(count)\"")
            XCTAssertFalse(try XCTUnwrap(result.project.audioTracks.first?.clips.first).muted)
            XCTAssertTrue(result.warnings.isEmpty)
        }
    }

    func testAnUnverifiedFirstChannelCannotEnableAnEntireRecording() throws {
        let body = #"<asset-clip ref="r2" duration="1s"><audio-channel-source srcCh="1"/></asset-clip>"#
        for layout in ["", #"audioSources="1""#, #"audioSources="bad" audioChannels="1""#,
                       #"audioSources="0" audioChannels="1""#, #"audioChannels="2""#] {
            try checkMuted(read(body, layout: layout))
        }
        let full = try read(#"<asset-clip ref="r2" duration="1s"/>"#, layout: "")
        XCTAssertFalse(try XCTUnwrap(full.project.audioTracks.first?.clips.first).muted)
        XCTAssertTrue(full.warnings.isEmpty)
        let unknownPair = "<asset-clip ref=\"r2\" duration=\"1s\">" + disabled + second + "</asset-clip>"
        try checkMuted(read(unknownPair, layout: #"audioSources="2""#))
    }

    private let camera = #"hasVideo="1" format="r1" audioSources="2" audioChannels="2""#

    func testVideoOnlyRequestNeverPlaysAnAudioOnlyAssetOrCompound() throws {
        let audio = #"<asset-clip ref="r2" duration="2s" srcEnable="video"/>"#
        let compound = #"<ref-clip ref="mix" duration="2s" srcEnable="video"/>"#
        let extra = """
        <media id="mix"><sequence format="r1" duration="2s"><spine>
            <asset-clip ref="r2" duration="2s"/>
        </spine></sequence></media>
        """
        for result in [try read(audio), try read(compound, extra: extra)] {
            XCTAssertTrue(try XCTUnwrap(result.project.audioTracks.first?.clips.first).muted)
            XCTAssertEqual(result.project.problems(), [])
        }
    }

    func testConflictingChannelWidthsMuteEarlierAndLaterUsesIncludingCompoundEdits() throws {
        let layout = #"hasVideo="1" format="r1" audioSources="2" audioChannels="3""#
        let first = """
        <asset-clip ref="r2" start="3s" duration="3s" audioDuration="2s">
            \(disabled)<audio-channel-source srcCh="2,3"/>
        </asset-clip>
        """
        let later = """
        <asset-clip ref="r2" offset="3s" start="6s" duration="3s">
            <audio-channel-source srcCh="1,2"/><audio-channel-source srcCh="3" enabled="0"/>
        </asset-clip>
        """
        let extra = """
        <media id="mix"><sequence format="r1" duration="3s"><spine>\(first)</spine></sequence></media>
        """
        let compound = #"<ref-clip ref="mix" duration="3s"/>"#
        for nested in [false, true] {
            let result = try read((nested ? compound : first) + later, layout: layout, extra: extra)
            let project = result.project
            let tracks = nested ? try XCTUnwrap(project.nested.first).tracks : project.tracks
            XCTAssertTrue(try XCTUnwrap(tracks.first { $0.kind == .audio }?.clips.first).muted)
            XCTAssertTrue(try XCTUnwrap(project.videoTracks.first?.clips.last).muted)
            XCTAssertEqual(project.media.first { $0.kind == .video }?.audioStreams?.map(\.channels), [0, 0])
            XCTAssertTrue(result.warnings.contains { $0.contains("conflicting") && $0.contains("muted") })
            XCTAssertEqual(project.problems(), [])
        }
    }

    func testSplitCameraAndComponentEditsKeepOnlyTheChosenMicrophoneRange() throws {
        let short = #"<audio-channel-source srcCh="2" start="3603s" duration="1s"/>"#
        let cases = [
            (#"audioStart="3603s" audioDuration="1s""#, second),
            ("", short),
            (#"audioStart="3602s" audioDuration="3s""#, short)
        ]
        for (split, component) in cases {
            let take = """
            <asset-clip ref="r2" offset="1s" start="3602s" duration="4s" \(split)>
                <adjust-volume amount="-6dB"/>\(disabled)\(component)
            </asset-clip>
            """
            let result = try read(take, layout: camera, timecode: "3600s")
            XCTAssertTrue(result.warnings.isEmpty, "\(result.warnings)")
            let p = result.project
            let video = try XCTUnwrap(p.videoTracks.first?.clips.first)
            XCTAssertTrue(video.muted)
            XCTAssertEqual(video.start, Time(seconds: 1))
            XCTAssertEqual(video.duration, Time(seconds: 4))
            let audio = try XCTUnwrap(p.audioTracks.first?.clips.first)
            XCTAssertFalse(audio.muted)
            XCTAssertEqual(audio.audioStreamIndex, 1)
            XCTAssertEqual(audio.start, Time(seconds: 2))
            XCTAssertEqual(audio.sourceStart, Time(seconds: 3))
            XCTAssertEqual(audio.duration, Time(seconds: 1))
            XCTAssertEqual(audio.volume, pow(10, -6.0 / 20), accuracy: 0.000001)
            XCTAssertEqual(p.problems(), [])
        }
    }

    func testAnEarlyAndALateSoundCanOverlapWithoutCuttingEitherMicrophone() throws {
        let body = """
        <asset-clip ref="r2" start="1s" duration="3s" audioStart="1s" audioDuration="4s">\(disabled)\(second)</asset-clip>
        <asset-clip ref="r2" start="6s" duration="3s" audioStart="5s" audioDuration="4s">\(disabled)\(second)</asset-clip>
        """
        let result = try read(body, layout: camera)
        let sounds = result.project.audioTracks.flatMap(\.clips).sorted { $0.start < $1.start }
        XCTAssertEqual(sounds.map(\.start), [.zero, Time(seconds: 2)])
        XCTAssertEqual(sounds.map(\.duration), [Time(seconds: 4), Time(seconds: 4)])
        XCTAssertEqual(sounds.map(\.sourceStart), [Time(seconds: 1), Time(seconds: 5)])
        XCTAssertTrue(result.project.videoTracks.flatMap(\.clips).allSatisfy(\.muted))
        XCTAssertEqual(result.project.problems(), [])
        XCTAssertTrue(result.warnings.isEmpty)
    }

    func testAudioOnlyBoundariesRoundInwardsAtNTSCAndKeepTheirSourceTime() throws {
        let body = #"<asset-clip ref="r2" duration="4s" audioStart="1s" audioDuration="1s"/>"#
        let result = try read(body, frame: "1001/30000s")
        let audio = try XCTUnwrap(result.project.audioTracks.first?.clips.first)
        XCTAssertEqual(audio.start, FrameRate.ntsc30.ceil(Time(seconds: 1)))
        XCTAssertEqual(audio.sourceStart, audio.start)
        XCTAssertEqual(audio.end, FrameRate.ntsc30.floor(Time(seconds: 2)))
        XCTAssertEqual(audio.audioStream, Clip.allAudioStreams)
        XCTAssertEqual(result.project.problems(), [])
    }

    func testWrappedSoundUsesItsOwnPositionAndSourceInsteadOfThePictureRange() throws {
        let body = """
        <clip offset="1s" duration="4s">
            <video ref="r2" offset="0s" start="1s" duration="4s"/>
            <audio ref="r2" offset="1s" start="5s" duration="2s" srcCh="2"/>
            \(disabled)\(second)
        </clip>
        """
        let result = try read(body, layout: camera)
        let p = result.project
        XCTAssertTrue(result.warnings.isEmpty, "\(result.warnings)")
        XCTAssertTrue(try XCTUnwrap(p.videoTracks.first?.clips.first).muted)
        let audio = try XCTUnwrap(p.audioTracks.first?.clips.first)
        XCTAssertEqual(audio.audioStreamIndex, 1)
        XCTAssertEqual(audio.start, Time(seconds: 2))
        XCTAssertEqual(audio.duration, Time(seconds: 2))
        XCTAssertEqual(audio.sourceStart, Time(seconds: 5))
        XCTAssertEqual(p.problems(), [])
        let picture = try read(#"<clip duration="4s"><video ref="r2" duration="4s"/></clip>"#, layout: camera)
        XCTAssertTrue(try XCTUnwrap(picture.project.videoTracks.first?.clips.first).muted)
    }

    private func levelKeys(_ quiet: String, _ loud: String) -> String {
        """
        <adjust-volume amount="0dB"><param name="amount"><keyframeAnimation>
            <keyframe time="\(quiet)" value="-96dB"/><keyframe time="\(loud)" value="0dB"/>
        </keyframeAnimation></param></adjust-volume>
        """
    }

    private func checkEarlyGain(_ project: Project, file: StaticString = #filePath, line: UInt = #line) throws {
        let sound = try XCTUnwrap(project.audioTracks.first?.clips.first, file: file, line: line)
        XCTAssertFalse(sound.muted, file: file, line: line)
        XCTAssertEqual(sound.audioStreamIndex, 1, file: file, line: line)
        let keys = sound.keyframes.volume
        XCTAssertEqual(keys.map(\.time), [Time(seconds: 2), Time(seconds: 3)], file: file, line: line)
        XCTAssertLessThan(try XCTUnwrap(keys.first?.value), 0.0001, file: file, line: line)
        XCTAssertEqual(try XCTUnwrap(keys.last?.value), 1, accuracy: 0.0001, file: file, line: line)
        XCTAssertEqual(project.problems(), [], file: file, line: line)
    }

    func testDialogueGainBeforePictureInPointSurvivesBothXMLFormats() throws {
        let body = """
        <asset-clip ref="r2" offset="2s" start="3603s" duration="3s" audioStart="3602s" audioDuration="3s">
            \(levelKeys("3602s", "3603s"))\(disabled)\(second)
        </asset-clip>
        """
        let result = try read(body, layout: camera, timecode: "3600s")
        XCTAssertTrue(result.warnings.isEmpty)
        try checkEarlyGain(result.project)
        for format in [ExchangeFormat.fcpxml, .xmeml] {
            let export = ExchangeExporter.export(result.project, format: format)
            let decoded = try ProjectImporter.importProject(data: export.data, fileName: export.fileName)
            try checkEarlyGain(decoded.project)
        }
    }

    func testWrappedGainUsesAudioTimecodeWhetherWrittenOnPieceOrParent() throws {
        for child in [false, true] {
            let body = """
            <clip offset="2s" start="1s" duration="3s" audioStart="1/2s" audioDuration="3s">
                \(child ? "" : levelKeys("1/2s", "3/2s"))
                <video ref="r2" start="3601s" offset="0s" duration="5s"/>
                <audio ref="r2" start="3602s" offset="1/2s" duration="5s">
                    \(child ? levelKeys("3602s", "3603s") : "")
                </audio>
                \(disabled)\(second)
            </clip>
            """
            let result = try read(body, layout: camera, timecode: "3600s")
            XCTAssertTrue(result.warnings.isEmpty)
            try checkEarlyGain(result.project)
        }
    }

    func testWrappedStaticLevelScalesGainKeysButTwoAnimationsCannotReplaceEachOther() throws {
        func wrapped(_ parent: String, _ child: String) throws -> ImportedProject {
            let body = """
            <clip offset="2s" start="1s" duration="3s" audioStart="1/2s" audioDuration="3s">
                \(parent)
                <video ref="r2" start="3601s" offset="0s" duration="5s"/>
                <audio ref="r2" start="3602s" offset="1/2s" duration="5s">\(child)</audio>
                \(disabled)\(second)
            </clip>
            """
            return try read(body, layout: camera, timecode: "3600s")
        }
        let parent = levelKeys("1/2s", "3/2s")
        let child = levelKeys("3602s", "3603s")
        try checkEarlyGain(wrapped(parent, #"<adjust-volume amount="0dB"/>"#).project)
        let quiet = #"<adjust-volume amount="-6dB"/>"#
        for result in [try wrapped(parent, quiet), try wrapped(quiet, child)] {
            let sound = try XCTUnwrap(result.project.audioTracks.first?.clips.first)
            XCTAssertFalse(sound.muted)
            XCTAssertEqual(try XCTUnwrap(sound.keyframes.volume.last?.value), pow(10, -6.0 / 20), accuracy: 0.0001)
        }
        let conflict = try wrapped(parent, child)
        XCTAssertTrue(try XCTUnwrap(conflict.project.videoTracks.first?.clips.first).muted)
        XCTAssertTrue(conflict.project.audioTracks.flatMap(\.clips).isEmpty)
        XCTAssertTrue(conflict.warnings.contains { $0.contains("muted") })
    }

    func testSplitEditsSurviveBothXMLFormats() throws {
        let cameraClip = """
        <asset-clip ref="r2" start="1s" duration="4s" audioStart="2s" audioDuration="1s">
            \(disabled)\(second)
        </asset-clip>
        """
        let p = try read(cameraClip, layout: camera).project
        for format in [ExchangeFormat.xmeml, .fcpxml] {
            let file = ExchangeExporter.export(p, format: format)
            let back = try ProjectImporter.importProject(data: Data(file.text.utf8), fileName: file.fileName).project
            XCTAssertTrue(try XCTUnwrap(back.videoTracks.first?.clips.first).muted)
            let sounds = back.audioTracks.flatMap(\.clips)
            XCTAssertEqual(sounds.count, 1)
            let audio = try XCTUnwrap(sounds.first)
            XCTAssertEqual(audio.audioStreamIndex, 1)
            XCTAssertEqual(audio.start, Time(seconds: 1))
            XCTAssertEqual(audio.duration, Time(seconds: 1))
            XCTAssertEqual(audio.sourceStart, Time(seconds: 2))
            XCTAssertFalse(audio.muted)
            XCTAssertEqual(back.problems(), [])
        }
    }

    func testMalformedRetimeOrConflictingTimingCannotRestoreSoundOutsideTheEdit() throws {
        let cases = [
            (#"audioStart="invalid" audioDuration="1s""#, disabled + second),
            (#"audioStart="1s" audioDuration="0s""#, disabled + second),
            ("", disabled + #"<audio-channel-source srcCh="2" start="1s" duration="bogus"/>"#),
            ("", #"<audio-channel-source srcCh="1" start="1s" duration="1s"/>"# + second),
            (#"audioStart="2s" audioDuration="1s""#,
             #"<timeMap><timept time="0s" value="0s"/><timept time="4s" value="8s"/></timeMap>"# + disabled + second)
        ]
        for (timing, components) in cases {
            let body = "<asset-clip ref=\"r2\" duration=\"4s\" \(timing)>" + components + "</asset-clip>"
            let result = try read(body, layout: camera)
            XCTAssertTrue(try XCTUnwrap(result.project.videoTracks.first?.clips.first).muted)
            XCTAssertTrue(result.project.audioTracks.flatMap(\.clips).allSatisfy(\.muted))
            XCTAssertTrue(result.warnings.contains { $0.contains("muted") })
        }
    }

    func testComponentAttenuationSurvivesAndUnsupportedMutesNeverBecomeFullVolume() throws {
        func component(_ command: String) -> String {
            "<audio-channel-source srcCh=\"2\">" + command + "</audio-channel-source>"
        }
        func clip(_ parts: String) -> String {
            "<asset-clip ref=\"r2\" duration=\"1s\">" + parts + "</asset-clip>"
        }
        let gain = component(#"<adjust-volume amount="-96dB"/>"#)
        let result = try read(clip(disabled + gain))
        let audio = try XCTUnwrap(result.project.audioTracks.first?.clips.first)
        XCTAssertEqual(audio.audioStreamIndex, 1)
        XCTAssertEqual(audio.volume, pow(10, -96.0 / 20), accuracy: 0.000001)
        try checkMuted(read(clip(disabled + component(#"<mute start="0s" duration="1s"/>"#))))
        try checkMuted(read(clip(#"<audio-channel-source srcCh="1"/>"# + gain)))
    }
}
