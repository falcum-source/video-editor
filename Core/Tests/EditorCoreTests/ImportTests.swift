import XCTest
@testable import EditorCore

/// Frames at 29.97.
private func f(_ n: Int64, _ rate: FrameRate = .ntsc30) -> Time { rate.time(ofFrame: n) }

private func load(_ text: String, _ name: String, rate: FrameRate? = nil) throws -> ImportedProject {
    try ProjectImporter.importProject(data: Data(text.utf8), fileName: name, frameRate: rate)
}

final class ImportTests: XCTestCase {
    // MARK: FCPXML

    static let fcpxml = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE fcpxml>
    <fcpxml version="1.11">
      <resources>
        <format id="r1" name="FFVideoFormat1080p2997" frameDuration="1001/30000s" width="1920" height="1080"/>
        <format id="r8" name="FFVideoFormatRateUndefined" width="800" height="600"/>
        <asset id="r2" name="Beach" start="0s" duration="300300/30000s" hasVideo="1" hasAudio="1" format="r1" audioSources="1">
          <media-rep kind="original-media" src="file:///Users/me/Movies/Beach%20Day.mov"/>
        </asset>
        <asset id="r3" name="Music" start="0s" duration="60s" hasAudio="1" audioSources="1">
          <media-rep kind="original-media" src="file:///Users/me/Music/song.m4a"/>
        </asset>
        <asset id="r4" name="City" start="3600s" duration="600600/30000s" hasVideo="1" hasAudio="1" format="r1">
          <media-rep kind="original-media" src="file:///Users/me/Movies/City.mov"/>
        </asset>
        <asset id="r7" name="Logo" start="0s" duration="0s" hasVideo="1" format="r8">
          <media-rep kind="original-media" src="file:///Users/me/Pictures/logo.png"/>
        </asset>
        <effect id="r5" name="Basic Title" uid=".../Titles.localized/Bumper:Opener.localized/Basic Title.localized/Basic Title.moti"/>
        <effect id="r6" name="Cross Dissolve" uid="FxPlug:4731E73A-8DAC-4113-9A30-AE85B1761265"/>
      </resources>
      <library>
        <event name="Trip">
          <project name="Holiday">
            <sequence format="r1" duration="390390/30000s" tcStart="0s" tcFormat="NDF" audioLayout="stereo" audioRate="48k">
              <spine>
                <asset-clip ref="r2" offset="0s" name="Beach" start="30030/30000s" duration="150150/30000s" tcFormat="NDF">
                  <adjust-volume amount="-6dB"/>
                  <marker start="60060/30000s" duration="1001/30000s" value="Wave"/>
                  <chapter-marker start="90090/30000s" duration="1001/30000s" value="Chapter 1" posterOffset="0s"/>
                  <asset-clip ref="r3" lane="-1" offset="30030/30000s" name="Music" start="0s" duration="120120/30000s" audioRole="music"/>
                  <title ref="r5" lane="1" offset="60060/30000s" name="Hello" start="0s" duration="60060/30000s">
                    <param name="Position" key="9999/999166631/999166633/1/100/101" value="0 -400"/>
                    <text>
                      <text-style ref="ts1">Hello world</text-style>
                    </text>
                    <text-style-def id="ts1">
                      <text-style font="Helvetica" fontSize="108" fontFace="Bold" fontColor="1 0 0 1" alignment="left"/>
                    </text-style-def>
                  </title>
                </asset-clip>
                <transition name="Cross Dissolve" offset="135135/30000s" duration="30030/30000s">
                  <filter-video ref="r6" name="Cross Dissolve"/>
                </transition>
                <asset-clip ref="r4" offset="150150/30000s" name="City" start="108300300/30000s" duration="90090/30000s">
                  <video ref="r7" lane="2" offset="108300300/30000s" name="Logo" duration="30030/30000s">
                    <adjust-transform position="10 -20" scale="0.5 0.5" rotation="90"/>
                  </video>
                  <filter-video ref="r6" name="Gaussian Blur"/>
                </asset-clip>
                <gap name="Gap" offset="240240/30000s" start="3600s" duration="60060/30000s"/>
                <asset-clip ref="r2" offset="300300/30000s" name="Beach 2" duration="30030/30000s" enabled="0"/>
                <asset-clip ref="r2" offset="330330/30000s" name="Fast" start="0s" duration="60060/30000s">
                  <timeMap>
                    <timept time="0s" value="0s" interp="linear"/>
                    <timept time="60060/30000s" value="120120/30000s" interp="linear"/>
                  </timeMap>
                </asset-clip>
              </spine>
            </sequence>
          </project>
        </event>
      </library>
    </fcpxml>
    """

    func testFCPXML() throws {
        let result = try load(Self.fcpxml, "Holiday.fcpxml")
        let p = result.project
        XCTAssertEqual(result.format, .fcpxml)
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(p.name, "Holiday")
        XCTAssertEqual(p.settings, ProjectSettings(width: 1920, height: 1080, frameRate: .ntsc30, sizeChosen: true))
        XCTAssertEqual(p.tracks.map(\.name), ["V1", "V2", "V3", "A1"])

        let v1 = p.tracks[0].clips
        XCTAssertEqual(v1.count, 3)
        XCTAssertEqual(v1.map(\.start), [f(0), f(150), f(330)])
        XCTAssertEqual(v1.map(\.duration), [f(150), f(90), f(60)])
        XCTAssertEqual(v1[0].sourceStart, f(30))
        XCTAssertEqual(v1[0].volume, pow(10, -6.0 / 20), accuracy: 1e-9)
        XCTAssertFalse(v1[0].muted)
        // City's file starts at 01:00:00:00; the clip starts 300 frames into it.
        XCTAssertEqual(v1[1].sourceStart, f(300))
        XCTAssertEqual(v1[1].transitionIn, Transition(kind: .crossDissolve, duration: f(30)))
        XCTAssertEqual(v1[2].speed, 2, accuracy: 1e-9)
        XCTAssertEqual(v1[2].sourceStart, .zero)

        let title = try XCTUnwrap(p.tracks[1].clips.first)
        XCTAssertEqual(title.start, f(30))
        XCTAssertEqual(title.duration, f(60))
        XCTAssertEqual(title.title?.text, "Hello world")
        XCTAssertEqual(title.title?.fontName, "Helvetica-Bold")
        XCTAssertEqual(title.title?.size ?? 0, 0.1, accuracy: 1e-9)
        XCTAssertEqual(title.title?.color, RGBA(1, 0, 0, 1))
        XCTAssertEqual(title.title?.alignment, .leading)
        XCTAssertEqual(p.mediaItem(title.mediaID)?.kind, .title)

        let logo = try XCTUnwrap(p.tracks[2].clips.first)
        XCTAssertEqual(logo.start, f(150))
        XCTAssertEqual(logo.duration, f(30))
        XCTAssertEqual(p.mediaItem(logo.mediaID)?.kind, .image)
        XCTAssertEqual(logo.transform.scale, 0.5)
        XCTAssertEqual(logo.transform.rotation, -90)
        XCTAssertEqual(logo.transform.x, 0.1 * 1080 / 1920, accuracy: 1e-9)
        XCTAssertEqual(logo.transform.y, 0.2, accuracy: 1e-9)

        let music = try XCTUnwrap(p.tracks[3].clips.first)
        XCTAssertEqual(music.start, .zero)
        XCTAssertEqual(music.duration, f(120))
        XCTAssertEqual(p.mediaItem(music.mediaID)?.kind, .audio)

        XCTAssertEqual(p.markers.map(\.time), [f(30), f(60)])
        XCTAssertEqual(p.markers.map(\.name), ["Wave", "Chapter 1"])
        XCTAssertEqual(p.markers.map(\.color), [.blue, .orange])

        XCTAssertEqual(result.media.map(\.name), ["Beach", "Music", "City", "Logo"])
        XCTAssertEqual(result.media[0].originalFileName, "Beach Day.mov")
        XCTAssertEqual(result.media[0].originalPath, "file:///Users/me/Movies/Beach%20Day.mov")
        XCTAssertEqual(result.media[0].duration, f(300))
        XCTAssertEqual(result.media[0].frameRate, .ntsc30)
        XCTAssertTrue(result.media.allSatisfy { !$0.sourceTimesAreTimecode })
        XCTAssertEqual(p.unlinkedMedia.map(\.id), result.media.map(\.id))
        XCTAssertTrue(p.media.allSatisfy { $0.fileName.isEmpty })

        XCTAssertTrue(result.warnings.contains { $0.contains("Beach 2") && $0.contains("disabled") })
        XCTAssertTrue(result.warnings.contains { $0.contains("Gaussian Blur") })
        XCTAssertTrue(result.warnings.contains { $0.contains("position") })
        // Survives saving.
        XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(p)), p)
    }

    /// Lanes, a secondary storyline, a compound clip, overlapping connected clips and a fade from an empty spot,
    /// at 25 frames per second.
    func testFCPXMLLanesStorylinesAndCompounds() throws {
        let xml = """
        <fcpxml version="1.10">
          <resources>
            <format id="r1" frameDuration="100/2500s" width="3840" height="2160"/>
            <asset id="a" name="A" start="0s" duration="20s" hasVideo="1" hasAudio="1" format="r1" src="file:///a.mov"/>
            <asset id="b" name="B" start="0s" duration="20s" hasVideo="1" format="r1" src="file:///b.mov"/>
            <media id="m1" name="Compound">
              <sequence format="r1" duration="4s" tcStart="0s">
                <spine>
                  <asset-clip ref="a" offset="0s" name="InA" start="10s" duration="2s"/>
                  <asset-clip ref="b" offset="2s" name="InB" start="0s" duration="2s"/>
                </spine>
              </sequence>
            </media>
          </resources>
          <project name="Lanes">
            <sequence format="r1" tcStart="3600s">
              <spine>
                <transition name="Fade" offset="3600s" duration="1s"/>
                <asset-clip ref="a" offset="3600s" name="Main" start="0s" duration="10s">
                  <asset-clip ref="b" lane="1" offset="1s" name="Over1" start="0s" duration="3s"/>
                  <asset-clip ref="b" lane="1" offset="2s" name="Over2" start="5s" duration="3s"/>
                  <spine lane="2" offset="5s">
                    <asset-clip ref="a" offset="5s" name="S1" start="1s" duration="1s"/>
                    <asset-clip ref="b" offset="6s" name="S2" start="2s" duration="1s"/>
                  </spine>
                </asset-clip>
                <ref-clip ref="m1" offset="3610s" name="Compound" start="1s" duration="2s"/>
              </spine>
            </sequence>
          </project>
        </fcpxml>
        """
        let result = try load(xml, "lanes.fcpxml")
        let p = result.project
        let rate = FrameRate.fps25
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(p.settings.frameRate, rate)
        XCTAssertEqual(p.settings.width, 3840)
        XCTAssertEqual(p.tracks.map(\.name), ["V1", "V2", "V3", "A1"])
        let v1 = p.tracks[0].clips, v2 = p.tracks[1].clips, v3 = p.tracks[2].clips
        // Main fades in from nothing; the compound clip shows 1–3 s of its contents (InA, then InB).
        XCTAssertEqual(v1.map(\.start), [.zero, f(250, rate)])
        XCTAssertEqual(v1[0].fadeIn, f(25, rate))
        XCTAssertTrue(p.isCompoundClip(v1[1]))
        XCTAssertEqual(v1[1].sourceStart, f(25, rate))
        XCTAssertEqual(v1[1].duration, f(50, rate))
        let nested = try XCTUnwrap(p.nestedSequence(v1[1].mediaID))
        XCTAssertEqual(nested.name, "Compound")
        XCTAssertEqual(p.mediaItem(v1[1].mediaID)?.name, "Compound")
        let inner = nested.tracks.filter { $0.kind == .video }.flatMap(\.clips)
        XCTAssertEqual(inner.map(\.start), [.zero, f(50, rate)])
        XCTAssertEqual(inner.map(\.sourceStart), [f(250, rate), .zero])
        XCTAssertEqual(inner.map(\.duration), [f(50, rate), f(50, rate)])
        // No file to relink for it.
        XCTAssertFalse(result.media.contains { $0.name == "Compound" })
        // Over2 overlapped Over1 by two seconds: cut back to where Over1 ends.
        XCTAssertEqual(v2.map(\.start), [f(25, rate), f(100, rate)])
        XCTAssertEqual(v2[1].duration, f(25, rate))
        XCTAssertEqual(v2[1].sourceStart, f(175, rate))
        XCTAssertTrue(result.warnings.contains { $0.contains("overlapping") })
        // The storyline's clips follow each other on lane 2.
        XCTAssertEqual(v3.map(\.start), [f(125, rate), f(150, rate)])
        XCTAssertEqual(v3.map(\.sourceStart), [f(25, rate), f(50, rate)])
        // B has no sound: its clips are silent; Main's sound plays with it.
        XCTAssertTrue(v2.allSatisfy(\.muted))
        XCTAssertFalse(v1[0].muted)
        XCTAssertFalse(result.warnings.contains { $0.contains("Compound") })
    }

    // MARK: Final Cut Pro 7 XML

    static let xmeml = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE xmeml>
    <xmeml version="4">
      <sequence id="sequence-1">
        <name>Premiere Cut</name>
        <duration>320</duration>
        <rate><timebase>30</timebase><ntsc>TRUE</ntsc></rate>
        <media>
          <video>
            <format><samplecharacteristics>
              <rate><timebase>30</timebase><ntsc>TRUE</ntsc></rate>
              <width>1280</width><height>720</height>
            </samplecharacteristics></format>
            <track>
              <clipitem id="clipitem-1">
                <name>A cam</name><enabled>TRUE</enabled><duration>900</duration>
                <rate><timebase>30</timebase><ntsc>TRUE</ntsc></rate>
                <start>0</start><end>100</end><in>10</in><out>110</out>
                <file id="file-1">
                  <name>A cam.mov</name>
                  <pathurl>file://localhost/Users/me/Footage/A%20cam.mov</pathurl>
                  <rate><timebase>30</timebase><ntsc>TRUE</ntsc></rate>
                  <duration>900</duration>
                  <timecode><string>00:00:00;00</string><reel><name>A001</name></reel></timecode>
                  <media>
                    <video><samplecharacteristics><width>1920</width><height>1080</height></samplecharacteristics></video>
                    <audio><channelcount>2</channelcount></audio>
                  </media>
                </file>
              </clipitem>
              <transitionitem>
                <start>90</start><end>110</end><alignment>center</alignment>
                <rate><timebase>30</timebase><ntsc>TRUE</ntsc></rate>
                <effect><name>Cross Dissolve</name><effectid>Cross Dissolve</effectid><effecttype>transition</effecttype><mediatype>video</mediatype></effect>
              </transitionitem>
              <clipitem id="clipitem-2">
                <name>B cam</name><enabled>TRUE</enabled>
                <start>100</start><end>200</end><in>0</in><out>100</out>
                <file id="file-2">
                  <name>B cam.mp4</name><pathurl>file://localhost/Users/me/Footage/B%20cam.mp4</pathurl>
                  <duration>300</duration>
                  <media><video/></media>
                </file>
                <filter><effect><name>Gaussian Blur</name><effectid>GaussianBlur</effectid></effect></filter>
              </clipitem>
              <clipitem id="clipitem-3">
                <name>A cam fast</name><enabled>TRUE</enabled>
                <start>200</start><end>250</end><in>300</in><out>400</out>
                <file id="file-1"/>
                <filter><effect><name>Time Remap</name><effectid>timeremap</effectid>
                  <parameter><parameterid>speed</parameterid><value>200</value></parameter>
                  <parameter><parameterid>reverse</parameterid><value>FALSE</value></parameter>
                </effect></filter>
              </clipitem>
              <clipitem id="clipitem-4">
                <name>Off</name><enabled>FALSE</enabled>
                <start>250</start><end>260</end><in>0</in><out>10</out>
                <file id="file-1"/>
              </clipitem>
              <generatoritem id="generator-1">
                <name>Text</name><enabled>TRUE</enabled>
                <start>260</start><end>320</end><in>0</in><out>60</out>
                <effect><name>Text</name><effectid>Text</effectid><effecttype>generator</effecttype>
                  <parameter><parameterid>str</parameterid><value>Chapter One</value></parameter>
                  <parameter><parameterid>fontsize</parameterid><value>48</value></parameter>
                  <parameter><parameterid>fontcolor</parameterid><value><alpha>255</alpha><red>255</red><green>255</green><blue>0</blue></value></parameter>
                  <parameter><parameterid>alignment</parameterid><value>3</value></parameter>
                </effect>
              </generatoritem>
            </track>
            <track>
              <clipitem id="clipitem-5">
                <name>logo.png</name>
                <start>0</start><end>60</end><in>0</in><out>60</out>
                <file id="file-3"><name>logo.png</name><pathurl>file://localhost/Users/me/logo.png</pathurl><media><video/></media></file>
                <filter><effect><name>Opacity</name><effectid>opacity</effectid>
                  <parameter><parameterid>opacity</parameterid><value>50</value></parameter>
                </effect></filter>
              </clipitem>
            </track>
          </video>
          <audio>
            <track>
              <clipitem id="clipitem-6">
                <name>A cam</name><start>0</start><end>100</end><in>10</in><out>110</out>
                <file id="file-1"/>
                <sourcetrack><mediatype>audio</mediatype><trackindex>1</trackindex></sourcetrack>
                <filter><effect><name>Audio Levels</name><effectid>audiolevels</effectid>
                  <parameter><parameterid>level</parameterid><value>0.5</value></parameter>
                </effect></filter>
              </clipitem>
            </track>
            <track>
              <clipitem id="clipitem-7">
                <name>A cam</name><start>0</start><end>100</end><in>10</in><out>110</out>
                <file id="file-1"/>
                <sourcetrack><mediatype>audio</mediatype><trackindex>2</trackindex></sourcetrack>
              </clipitem>
            </track>
          </audio>
        </media>
        <marker><name>Look</name><comment>here</comment><in>45</in><out>-1</out></marker>
      </sequence>
    </xmeml>
    """

    func testXMEML() throws {
        let result = try load(Self.xmeml, "Premiere Cut.xml")
        let p = result.project
        XCTAssertEqual(result.format, .xmeml)
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(p.name, "Premiere Cut")
        XCTAssertEqual(p.settings, ProjectSettings(width: 1280, height: 720, frameRate: .ntsc30, sizeChosen: true))
        XCTAssertEqual(p.tracks.map(\.name), ["V1", "V2", "A1"])

        let v1 = p.tracks[0].clips
        XCTAssertEqual(v1.map(\.start), [f(0), f(100), f(200), f(260)])
        XCTAssertEqual(v1.map(\.duration), [f(100), f(100), f(50), f(60)])
        XCTAssertEqual(v1[0].sourceStart, f(10))
        XCTAssertEqual(v1[1].transitionIn, Transition(kind: .crossDissolve, duration: f(20)))
        XCTAssertEqual(v1[2].speed, 2, accuracy: 1e-9)
        XCTAssertEqual(v1[2].sourceStart, f(300))
        // Picture clips are silent: their sound is on the audio tracks.
        XCTAssertTrue(v1[0].muted)
        XCTAssertEqual(v1[3].title?.text, "Chapter One")
        XCTAssertEqual(v1[3].title?.size ?? 0, 0.1, accuracy: 1e-9)
        XCTAssertEqual(v1[3].title?.color, RGBA(1, 1, 0, 1))
        XCTAssertEqual(v1[3].title?.alignment, .trailing)

        let logo = try XCTUnwrap(p.tracks[1].clips.first)
        XCTAssertEqual(logo.opacity, 0.5)
        XCTAssertEqual(p.mediaItem(logo.mediaID)?.kind, .image)

        // The second channel's copy was merged.
        let a1 = p.tracks[2].clips
        XCTAssertEqual(a1.count, 1)
        XCTAssertEqual(a1[0].volume, 0.5)
        XCTAssertEqual(a1[0].mediaID, v1[0].mediaID)
        XCTAssertFalse(a1[0].muted)

        XCTAssertEqual(p.markers.map(\.time), [f(45)])
        XCTAssertEqual(p.markers.first?.name, "Look: here")

        let a = try XCTUnwrap(result.media.first)
        XCTAssertEqual(a.originalFileName, "A cam.mov")
        XCTAssertEqual(a.reel, "A001")
        XCTAssertEqual(a.kind, .video)
        XCTAssertTrue(a.hasAudio)
        XCTAssertEqual(a.width, 1920)
        XCTAssertEqual(a.duration, f(900))
        XCTAssertEqual(result.media.map(\.kind), [.video, .video, .image])
        XCTAssertFalse(result.media[1].hasAudio)

        XCTAssertTrue(result.warnings.contains { $0.contains("Off") })
        XCTAssertTrue(result.warnings.contains { $0.contains("Gaussian Blur") })
        XCTAssertTrue(result.warnings.contains { $0.contains("merged") })
    }

    /// 23.976 with transitions written as -1 ends (the cut is in the transition's middle) and a fade from nothing.
    func testXMEMLTransitionEndsAndNTSC24() throws {
        let xml = """
        <xmeml version="5"><project><children><sequence>
          <name>Film</name>
          <rate><timebase>24</timebase><ntsc>TRUE</ntsc></rate>
          <media><video><track>
            <transitionitem><start>0</start><end>12</end><alignment>start-black</alignment>
              <effect><name>Cross Dissolve</name></effect></transitionitem>
            <clipitem id="c1"><name>One</name><start>0</start><end>-1</end><in>0</in><out>48</out>
              <file id="f1"><name>one.mov</name><pathurl>file:///one.mov</pathurl><duration>480</duration><media><video/><audio/></media></file></clipitem>
            <transitionitem><start>36</start><end>60</end><alignment>center</alignment>
              <effect><name>Dip to Black</name></effect></transitionitem>
            <clipitem id="c2"><name>Two</name><start>-1</start><end>96</end><in>100</in><out>148</out>
              <file id="f1"/></clipitem>
          </track></video></media>
        </sequence></children></project></xmeml>
        """
        let result = try load(xml, "film.xml")
        let p = result.project
        let rate = FrameRate.ntsc24
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(p.settings.frameRate, rate)
        let clips = p.tracks[0].clips
        XCTAssertEqual(clips.map(\.start), [.zero, f(48, rate)])
        XCTAssertEqual(clips.map(\.duration), [f(48, rate), f(48, rate)])
        XCTAssertEqual(clips[0].fadeIn, f(12, rate))
        XCTAssertEqual(clips[1].transitionIn, Transition(kind: .dipToBlack, duration: f(24, rate)))
        XCTAssertEqual(clips[1].sourceStart, f(100, rate))
    }

    // MARK: EDL

    static let edl = """
    TITLE: Trailer Cut
    FCM: DROP FRAME

    001  TAPE1    V     C        01:00:10;00 01:00:15;00 01:00:00;00 01:00:05;00
    * FROM CLIP NAME: Beach.mov
    002  TAPE1    AA    C        01:00:10;00 01:00:15;00 01:00:00;00 01:00:05;00
    * FROM CLIP NAME: Beach.mov
    003  TAPE1    V     C        01:00:15;00 01:00:15;00 01:00:05;00 01:00:05;00
    003  TAPE2    V     D    030 00:00:20;00 00:00:30;00 01:00:05;00 01:00:15;00
    * FROM CLIP NAME: Beach.mov
    * TO CLIP NAME: City.mov
    * SOURCE FILE: /Volumes/Media/City.mov
    004  BL       V     C        00:00:00;00 00:00:02;00 01:00:15;00 01:00:17;00
    005  TAPE3    V     C        00:01:00;00 00:01:02;00 01:00:17;00 01:00:19;00
    M2   TAPE3       060.0                00:01:00;00
    * FROM CLIP NAME: Fast.mov
    006  TAPE1    V     C        01:09:59;28 01:10:00;02 01:00:19;00 01:00:19;04
    007  TAPE1    V     K    O   01:00:00;00 01:00:01;00 01:00:19;04 01:00:20;04
    """

    func testEDL() throws {
        let result = try load(Self.edl, "trailer.edl")
        let p = result.project
        XCTAssertEqual(result.format, .edl)
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(p.name, "Trailer Cut")
        XCTAssertEqual(p.settings.frameRate, .ntsc30)
        XCTAssertEqual(p.tracks.map(\.name), ["V1", "A1"])

        let v = p.tracks[0].clips
        // The dissolve's cut is in its middle: Beach plays 15 frames on, City starts 15 frames in.
        XCTAssertEqual(v.map(\.start), [f(0), f(165), f(510), f(570)])
        XCTAssertEqual(v.map(\.duration), [f(165), f(285), f(60), f(4)])
        XCTAssertEqual(v[1].transitionIn, Transition(kind: .crossDissolve, duration: f(30)))
        XCTAssertEqual(v[1].sourceStart, f(615))
        XCTAssertEqual(v[2].speed, 2, accuracy: 1e-9)
        // Sources are timecodes, drop-frame: 01:00:10;00 is frame 108192, 01:09:59;28 frame 125872.
        XCTAssertEqual(v[0].sourceStart, f(108_192))
        XCTAssertEqual(v[3].sourceStart, f(125_872))
        XCTAssertEqual(v[3].mediaID, v[0].mediaID, "the reel's clip name is used for its unnamed events")
        XCTAssertTrue(v.allSatisfy(\.muted))

        let a = p.tracks[1].clips
        XCTAssertEqual(a.count, 1)
        XCTAssertEqual(a[0].duration, f(150))
        XCTAssertEqual(a[0].mediaID, v[0].mediaID)

        XCTAssertEqual(result.media.map(\.name), ["Beach.mov", "City.mov", "Fast.mov"])
        XCTAssertEqual(result.media[1].originalPath, "/Volumes/Media/City.mov")
        XCTAssertEqual(result.media[0].reel, "TAPE1")
        XCTAssertTrue(result.media.allSatisfy(\.sourceTimesAreTimecode))
        XCTAssertTrue(result.warnings.contains { $0.contains("key") })
    }

    func testDropFrameTimecode() {
        func df(_ s: String) -> Int64 { EDLImporter.frames(Substring(s), perSecond: 30, drop: true) }
        XCTAssertEqual(df("00:00:59;29"), 1799)
        XCTAssertEqual(df("00:01:00;02"), 1800)
        XCTAssertEqual(df("00:10:00;00"), 17982)
        XCTAssertEqual(df("01:00:00;00"), 107_892)
        XCTAssertEqual(EDLImporter.frames("00:01:00:00", perSecond: 30, drop: false), 1800)
        XCTAssertEqual(EDLImporter.frames("00:01:00;04", perSecond: 60, drop: true), 3600)
    }

    func testEDLRateIsGuessedOrGiven() throws {
        let text = """
        001  AX       V     C        00:00:00:00 00:00:01:00 00:00:00:00 00:00:01:00
        * FROM CLIP NAME: a.mov
        002  AX       V     C        00:00:00:00 00:00:00:24 00:00:01:00 00:00:01:24
        * FROM CLIP NAME: b.mov
        """
        let guessed = try load(text, "cut.edl")
        XCTAssertEqual(guessed.project.settings.frameRate, .fps25)
        XCTAssertTrue(guessed.warnings.contains { $0.contains("frame rate") })
        XCTAssertEqual(guessed.project.problems(), [])
        let given = try load(text, "cut.edl", rate: .fps30)
        XCTAssertEqual(given.project.settings.frameRate, .fps30)
        XCTAssertEqual(given.project.tracks[0].clips.map(\.start), [.zero, s(1)])
        XCTAssertFalse(given.warnings.contains { $0.contains("frame rate") })
    }

    // MARK: Relinking

    func testRelinkShiftsTimecodeAndTrims() throws {
        var p = try load(Self.edl, "trailer.edl").project
        let beach = try XCTUnwrap(p.media.first { $0.name == "Beach.mov" })
        // The real file starts at 01:00:00;00 and is 20 seconds long: the clip at 01:09:59;28 is past its end.
        let file = MediaItem(name: "Beach.mov", kind: .video, fileName: "X.mov", duration: s(20), width: 1920,
                             height: 1080, frameRate: .ntsc30, hasAudio: true)
        let notes = try p.relink(beach.id, to: file, timecodeStart: f(107_892))
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(p.mediaItem(beach.id)?.fileName, "X.mov")
        XCTAssertEqual(p.mediaItem(beach.id)?.duration, s(20))
        XCTAssertEqual(p.tracks[0].clips.first?.sourceStart, f(300))
        XCTAssertFalse(p.tracks[0].clips.contains { $0.start == f(570) })
        XCTAssertTrue(notes.contains { $0.contains("taken out") })
        XCTAssertFalse(p.unlinkedMedia.contains { $0.id == beach.id })
    }

    func testRelinkShortensAndDropsWrongKind() throws {
        var p = try load(Self.xmeml, "x.xml").project
        let a = try XCTUnwrap(p.media.first { $0.name == "A cam.mov" })
        // Shorter than the edit thought, and without sound: its audio clip goes.
        let file = MediaItem(name: "", kind: .video, fileName: "A.mov", duration: f(320), width: 1920, height: 1080,
                             frameRate: .ntsc30, hasAudio: false)
        let notes = try p.relink(a.id, to: file)
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(p.mediaItem(a.id)?.name, "A cam.mov")
        XCTAssertTrue(p.tracks.first { $0.kind == .audio }!.clips.isEmpty)
        // The fast clip asked for frames 300–400; the file has 320.
        let fast = try XCTUnwrap(p.tracks[0].clips.first { $0.start == f(200) })
        XCTAssertEqual(fast.duration, f(10))
        XCTAssertEqual(notes.count, 2)
        XCTAssertThrowsError(try p.relink(UUID(), to: file))
    }

    // MARK: Detecting and bad files

    func testDetect() {
        XCTAssertEqual(ImportFormat.detect(data: Data(Self.fcpxml.utf8), fileName: "a.xml"), .fcpxml)
        XCTAssertEqual(ImportFormat.detect(data: Data(Self.xmeml.utf8), fileName: "a.xml"), .xmeml)
        XCTAssertEqual(ImportFormat.detect(data: Data(Self.edl.utf8), fileName: "a.txt"), .edl)
        XCTAssertEqual(ImportFormat.detect(data: Data("hello".utf8), fileName: "a.edl"), .edl)
        XCTAssertNil(ImportFormat.detect(data: Data("hello".utf8), fileName: "a.txt"))
        XCTAssertNil(ImportFormat.detect(data: Data("<plist></plist>".utf8), fileName: "a.xml"))
    }

    func testBadFilesThrowInsteadOfCrashing() {
        XCTAssertThrowsError(try load("nothing here", "a.txt")) { XCTAssertEqual($0 as? ImportError, .unknownFormat) }
        XCTAssertThrowsError(try load("<fcpxml version=\"1.10\"><resources>", "a.fcpxml"))
        XCTAssertThrowsError(try load("<fcpxml version=\"1.10\"><resources/></fcpxml>", "a.fcpxml")) {
            XCTAssertEqual($0 as? ImportError, .noSequence)
        }
        XCTAssertThrowsError(try load("TITLE: x\n", "a.edl")) { XCTAssertEqual($0 as? ImportError, .noSequence) }
        // Odd but readable: unknown elements, missing refs and zero lengths only give warnings.
        let odd = """
        <fcpxml version="1.10"><resources><format id="r1" frameDuration="1/30s"/></resources>
        <project name="Odd"><sequence format="r1"><spine>
          <asset-clip ref="nope" offset="0s" duration="1s" name="Missing"/>
          <mystery offset="1s" duration="1s"/>
          <video ref="r1" offset="1s" duration="0s"/>
          <gap offset="1s" duration="1s"/>
        </spine></sequence></project></fcpxml>
        """
        let result = try? load(odd, "odd.fcpxml")
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.project.problems(), [])
        XCTAssertFalse(result?.warnings.isEmpty ?? true)
    }

    func testRationalTimes() {
        XCTAssertEqual(ImportTime.rational("1001/30000s"), FrameRate.ntsc30.frame)
        XCTAssertEqual(ImportTime.rational("5s"), s(5))
        XCTAssertEqual(ImportTime.rational("3600s"), s(3600))
        XCTAssertEqual(ImportTime.rational("0s"), .zero)
        XCTAssertEqual(ImportTime.rational("100/2500s"), FrameRate.fps25.frame)
        XCTAssertNil(ImportTime.rational("x"))
        XCTAssertEqual(ImportTime.frames(30000, .ntsc30), s(1001))
    }

    /// Damaged files (lines dropped, numbers changed) never crash an import, and what is imported has no problems.
    func testDamagedFilesNeverBreakTheModel() {
        struct Seeded: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return state
            }
        }
        var rng = Seeded(state: 42)
        let samples = [(Self.fcpxml, "a.fcpxml"), (Self.xmeml, "a.xml"), (Self.edl, "a.edl")]
        let numbers = ["0", "-1", "1", "999999999999999999", "-5", "1/0s", "7/3s", "NaN", "1e300", "24", "30000"]
        var imported = 0
        for _ in 0..<300 {
            let (text, name) = samples.randomElement(using: &rng)!
            var lines = text.components(separatedBy: "\n")
            for _ in 0..<Int.random(in: 1...4, using: &rng) {
                let i = Int.random(in: 0..<lines.count, using: &rng)
                if Bool.random(using: &rng) {
                    lines.remove(at: i)
                } else {
                    // Swap the first number on the line for an odd one.
                    let line = lines[i]
                    if let r = line.range(of: "[0-9]+(/[0-9]+s)?", options: .regularExpression) {
                        lines[i] = line.replacingCharacters(in: r, with: numbers.randomElement(using: &rng)!)
                    }
                }
            }
            guard let result = try? load(lines.joined(separator: "\n"), name) else { continue }
            imported += 1
            XCTAssertEqual(result.project.problems(), [], lines.joined(separator: "\n"))
        }
        XCTAssertGreaterThan(imported, 50)
    }
}
