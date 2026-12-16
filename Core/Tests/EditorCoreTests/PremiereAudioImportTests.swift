import XCTest
@testable import EditorCore

final class PremiereAudioImportTests: XCTestCase {
    func testOneFrameOfARetimedMicKeepsItsRecordingInPointInEitherDirection() throws {
        let rate = FrameRate.ntsc30
        let offset = rate.time(ofFrame: 16)
        for speed in [0.125, 0.5, 1.25] {
            for reverse in [false, true] {
                var p = Project(name: "Split")
                p.settings.frameRate = rate
                var item = MediaItem(name: "Interview", kind: .video, fileName: "show.mov",
                                     duration: rate.time(ofFrame: 116), frameRate: rate, hasAudio: true)
                item.audioStreams = [.init(index: 0, trackID: 11, channels: 2), .init(index: 1, trackID: 22, channels: 1)]
                p.media = [item]
                let video = try p.insert(media: item.id, inTrack: p.videoTracks[0].id, at: .zero, streams: .separate)
                try p.trimStart(video.id, to: offset)
                try p.setSpeed(video.id, speed)
                try p.setReversed(video.id, reverse)
                let mic = try XCTUnwrap(p.audioTracks.last?.clips.first)
                let cut = try p.trimEdgeAlone(mic.id, atStart: reverse, to: reverse ? mic.end - rate.frame : mic.start + rate.frame)
                XCTAssertEqual(cut.sourceStart, offset)
                let out = ExchangeExporter.export(p, format: .xmeml)
                XCTAssertEqual(out.text.components(separatedBy: "<appspecificdata>").count, 2)
                let back = try ProjectImporter.importProject(data: out.data, fileName: out.fileName).project
                let sounds = back.audioTracks.flatMap(\.clips)
                XCTAssertEqual(sounds.map(\.audioStreamIndex).sorted(), [0, 1])
                let imported = try XCTUnwrap(sounds.first { $0.audioStreamIndex == 1 })
                XCTAssertEqual(imported.range, cut.range)
                XCTAssertEqual(imported.sourceStart, offset)
                XCTAssertEqual(imported.reversed, reverse)
                XCTAssertEqual(imported.speed, speed)
            }
        }
    }

    func testPremiereRetimedInPointsAndStaleTimingTagsStillUseTheClipClock() throws {
        // Premiere can write 16 retimed frames for source frame 2 at 12.5%.
        for tag in ["", "<appspecificdata><appname>Premiere Pro</appname><data>source-frames-v1 16 17 12.5</data></appspecificdata>",
                    "<appspecificdata><appname>Destinova Studio</appname><data>source-frames-v1 8 9 12.5</data></appspecificdata>",
                    "<appspecificdata><appname>Destinova Studio</appname><data>source-frames-v1 16 17 50</data></appspecificdata>"] {
            let xml = """
            <xmeml version="4"><sequence><name>Premiere Cut</name><rate><timebase>30</timebase></rate>
              <media><audio><track><clipitem id="clipitem-1">
                <start>0</start><end>1</end><in>16</in><out>17</out>
                <file id="file-1"><name>Mic</name><duration>120</duration><media><audio><channelcount>1</channelcount></audio></media></file>
                \(tag)
                <filter><effect><effectid>timeremap</effectid>
                  <parameter><parameterid>speed</parameterid><value>12.5</value></parameter>
                </effect></filter>
              </clipitem></track></audio></media>
            </sequence></xmeml>
            """
            let p = try ProjectImporter.importProject(data: Data(xml.utf8), fileName: "Premiere.xml").project
            let mic = try XCTUnwrap(p.audioTracks.first?.clips.first)
            XCTAssertEqual(mic.sourceStart, FrameRate.fps30.time(ofFrame: 2), tag)
        }
    }

    /// One linked stereo pair followed by a separate microphone. Track
    /// indexes here address channels, while file audio elements describe sources.
    private func read(_ widths: [Int], channels: [Int], grouped: Bool = false, disabled: Set<Int> = [],
                      linksByStrip: [[Int]]? = nil, filters: [Int: String] = [:], nested: Bool = false) throws -> ImportedProject {
        let audio = widths.map { $0 == 0 ? "<audio/>" : "<audio><channelcount>\($0)</channelcount></audio>" }.joined()
        let file = """
        <file id="f"><name>Take</name><pathurl>Media/take.wav</pathurl><duration>30</duration>
          <media>\(audio)</media>
        </file>
        """
        let tracks = channels.enumerated().map { i, n in
            let peers = linksByStrip?[i] ?? (grouped ? [1, 2] : [])
            let links = peers.map { other in
                """
                <link><linkclipref>c\(other)</linkclipref><mediatype>audio</mediatype><trackindex>\(other)</trackindex>
                  <clipindex>1</clipindex><groupindex>1</groupindex>
                </link>
                """
            }.joined()
            return """
            <track><clipitem id="c\(i + 1)">
              <enabled>\(disabled.contains(i + 1) ? "FALSE" : "TRUE")</enabled>
              <start>0</start><end>30</end><in>0</in><out>30</out>
              \(i == 0 ? file : "<file id=\"f\"/>")
              <sourcetrack><mediatype>audio</mediatype><trackindex>\(n)</trackindex></sourcetrack>
              \(links)\(filters[i + 1] ?? "")
            </clipitem></track>
            """
        }.joined()
        func sequence(_ id: String, _ content: String) -> String {
            """
            <sequence id="\(id)"><name>Demo</name><duration>30</duration><rate><timebase>30</timebase><ntsc>FALSE</ntsc></rate>
              <media><audio>\(content)</audio></media>
            </sequence>
            """
        }
        let inner = sequence("s", tracks)
        let outer = nested ? sequence("main", "<track><clipitem><start>0</start><end>30</end>\(inner)</clipitem></track>") : inner
        let xml = "<xmeml version=\"4\">\(outer)</xmeml>"
        return try ProjectImporter.importProject(data: Data(xml.utf8), fileName: "Demo.xml")
    }

    func testGroupedChannelsCannotPlayTheSeparateMic() throws {
        for nested in [false, true] {
            for includeMic in [false, true] {
                let result = try read([2, 1], channels: includeMic ? [1, 2, 3] : [1, 2], grouped: true, nested: nested)
                let project = result.project
                let tracks = nested ? try XCTUnwrap(project.nested.first).tracks : project.tracks
                let played = tracks.flatMap(\.clips).filter { !$0.muted }.map(\.audioStreamIndex)
                XCTAssertEqual(played, includeMic ? [0, 1] : [0])
                XCTAssertTrue(result.warnings.contains { $0.contains("stereo") })
                XCTAssertTrue(project.problems().isEmpty)
            }
        }
    }

    func testIncompletePairAndImpossibleIndexesAreSilent() throws {
        for result in [try read([2, 1], channels: [1, 2], grouped: true, disabled: [1]),
                       try read([1], channels: [2]), try read([2], channels: [8]), try read([2], channels: [0])] {
            XCTAssertTrue(try XCTUnwrap(result.project.audioTracks.first?.clips.first).muted)
            XCTAssertTrue(result.warnings.contains { $0.contains("muted") })
        }
    }

    func testLegacyStereoCopiesAndOrdinarySourceIndexesRemainPlayable() throws {
        for (widths, channels, expected) in [([1], [1], [0]), ([2], [1, 2], [0]), ([2, 1], [2], [1])] {
            let result = try read(widths, channels: channels)
            XCTAssertEqual(result.project.audioTracks.flatMap(\.clips).filter { !$0.muted }.map(\.audioStreamIndex), expected)
        }
    }

    func testRepeatedGroupNumbersOnlyPairChannelsInTheSameLinkSet() throws {
        let peers = [[1, 2], [2, 1], [3, 4], [4, 3]]
        for widths in [[2], [2, 1]] {
            for nested in [false, true] {
                for disabled: Set<Int> in [[], [2, 3]] {
                    let result = try read(widths, channels: [1, 2, 1, 2], disabled: disabled,
                                          linksByStrip: peers, nested: nested)
                    let tracks = nested ? try XCTUnwrap(result.project.nested.first).tracks : result.project.tracks
                    let sounds = tracks.flatMap(\.clips).filter { !$0.muted }
                    XCTAssertEqual(sounds.map(\.audioStreamIndex), disabled.isEmpty ? [0, 0] : [])
                    XCTAssertTrue(result.warnings.contains { $0.contains(disabled.isEmpty ? "stereo" : "muted") })
                }
            }
        }
    }

    func testGroupedChannelsWithUnknownWidthsOrConflictingLinksStaySilent() throws {
        for widths in [[], [0, 1], [6, 1], [2, 0]] {
            let result = try read(widths, channels: [1, 2], grouped: true, disabled: [1])
            XCTAssertTrue(try XCTUnwrap(result.project.audioTracks.first?.clips.first).muted)
            XCTAssertTrue(result.warnings.contains { $0.contains("muted") })
        }
        let conflict = try read([2, 1], channels: [1, 2], linksByStrip: [[1, 2], [2, 3]])
        XCTAssertEqual(conflict.project.audioTracks.flatMap(\.clips).map(\.muted), [true, true])
    }

    func testStereoPairCannotRestoreADisabledChannelOrIgnoreASeparateMute() throws {
        let silent = """
        <filter><effect><effectid>audiolevels</effectid>
        <parameter><parameterid>level</parameterid><value>0</value></parameter></effect></filter>
        """
        for grouped in [false, true] {
            for result in [try read([2], channels: [1, 2], grouped: grouped, disabled: [2]),
                           try read([2], channels: [1, 2], grouped: grouped, filters: [2: silent])] {
                let clips = result.project.audioTracks.flatMap(\.clips)
                XCTAssertFalse(clips.isEmpty)
                XCTAssertTrue(clips.allSatisfy(\.muted))
                XCTAssertTrue(result.warnings.contains { $0.contains("muted") })
            }
        }
    }

    func testParallelMixesOfASingleSourceKeepTheirOwnMutesAndLevels() throws {
        for width in [1, 2] {
            var project = Project(name: "Dub")
            var item = MediaItem(name: "Take", kind: .audio, fileName: "take.wav", duration: Time(seconds: 3), hasAudio: true)
            item.audioStreams = [MediaAudioStream(index: 0, trackID: 1, channels: width)]
            project.media = [item]
            let id = project.audioTracks[0].id
            var dub = try project.insert(media: item.id, inTrack: id, at: .zero)
            dub.id = UUID()
            dub.volume = 0.5
            project.tracks.append(Track(kind: .audio, name: "Dub", clips: [dub]))
            for muted in [false, true] {
                try project.setTrackMuted(id, muted)
                let xml = ExchangeExporter.export(project, format: .xmeml)
                let result = try ProjectImporter.importProject(data: xml.data, fileName: xml.fileName)
                let tracks = result.project.audioTracks
                XCTAssertEqual(tracks.map(\.muted), [muted, false])
                XCTAssertEqual(tracks.flatMap(\.clips).map(\.volume), [1, 0.5])
                XCTAssertTrue(result.project.problems().isEmpty)
            }
        }
    }
}
