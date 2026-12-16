import XCTest
@testable import EditorCore

final class PremiereAudioImportTests: XCTestCase {
    /// One linked stereo pair followed by a separate microphone. Track
    /// indexes here address channels, while file audio elements describe sources.
    private func read(_ widths: [Int], channels: [Int], grouped: Bool = false, disabled: Int? = nil,
                      nested: Bool = false) throws -> ImportedProject {
        let audio = widths.map { "<audio><channelcount>\($0)</channelcount></audio>" }.joined()
        let file = """
        <file id="f"><name>Take</name><pathurl>Media/take.wav</pathurl><duration>30</duration>
          <media>\(audio)</media>
        </file>
        """
        let links = grouped ? [1, 2].map { i in
            """
            <link><linkclipref>c\(i)</linkclipref><mediatype>audio</mediatype><trackindex>\(i)</trackindex>
              <clipindex>1</clipindex><groupindex>1</groupindex>
            </link>
            """
        }.joined() : ""
        let tracks = channels.enumerated().map { i, n in
            """
            <track><clipitem id="c\(n)">
              <enabled>\(disabled == n ? "FALSE" : "TRUE")</enabled>
              <start>0</start><end>30</end><in>0</in><out>30</out>
              \(i == 0 ? file : "<file id=\"f\"/>")
              <sourcetrack><mediatype>audio</mediatype><trackindex>\(n)</trackindex></sourcetrack>
              \(links)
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
        for result in [try read([2, 1], channels: [1, 2], grouped: true, disabled: 1),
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
}
