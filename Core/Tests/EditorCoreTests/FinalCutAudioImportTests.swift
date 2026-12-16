import XCTest
@testable import EditorCore

final class FinalCutAudioImportTests: XCTestCase {
    private let disabled = #"<audio-channel-source srcCh="1" enabled="0"/>"#
    private let second = #"<audio-channel-source srcCh="2"/>"#

    private func read(_ body: String, layout: String = #"audioSources="2" audioChannels="2""#) throws -> ImportedProject {
        let xml = """
        <fcpxml version="1.10">
          <resources>
            <format id="r1" frameDuration="1/30s" width="1920" height="1080"/>
            <asset id="r2" name="Take" start="0s" duration="1s" hasAudio="1" \(layout)>
              <media-rep kind="original-media" src="Media/reel.wav"/>
            </asset>
          </resources>
          <library><event name="Event"><project name="Demo">
            <sequence format="r1" duration="1s"><spine>\(body)</spine></sequence>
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
