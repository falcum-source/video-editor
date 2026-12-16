import EditorCore
import XCTest
@testable import Editor

final class MediaTrimmerTests: XCTestCase {
    private let source = [
        MediaAudioStream(index: 0, trackID: 3, channels: 2, name: "Game"),
        MediaAudioStream(index: 1, trackID: 7, channels: 1, name: "Mic")
    ]
    private var item: MediaItem {
        var item = MediaItem(name: "Game", kind: .video, fileName: "game.mov",
                             duration: Time(seconds: 2), hasAudio: true)
        item.audioStreams = source
        return item
    }

    func testTrackLossReorderingAndAmbiguousIDsFail() throws {
        var legacy = item
        legacy.audioStreams = nil
        XCTAssertNoThrow(try MediaTrimmer.verifySource(item: legacy, original: source))
        XCTAssertThrowsError(try MediaTrimmer.verifySource(item: item, original: [source[0]]))
        XCTAssertThrowsError(try MediaTrimmer.verifySource(item: item, original: source + [
            MediaAudioStream(index: 2, trackID: 9)
        ]))
        var changed = source
        changed[0].trackID = 8
        XCTAssertThrowsError(try MediaTrimmer.verifySource(item: item, original: changed))
        var swapped = source
        swapped[0].trackID = 7
        swapped[1].trackID = 3
        var unnamed = source
        unnamed[1].name = nil
        unnamed[1].trackID = 8
        for copy in [[source[0]], swapped, unnamed, [source[0], source[0]]] {
            XCTAssertThrowsError(try MediaTrimmer.verifiedStreams(item: legacy, original: source, copied: copy))
        }
    }

    func testRenumberedTrimRecordsRealIDsAndPreservesSavedLabels() throws {
        var saved = item
        saved.audioStreams?[1].name = "Host mic"
        var copied = source
        copied[0].trackID = 9
        copied[1].trackID = 10
        copied[0].duration = Time(seconds: 2.01)
        copied[1].duration = Time(seconds: 1.95)
        let streams = try MediaTrimmer.verifiedStreams(item: saved, original: source, copied: copied)
        var project = Project(name: "Test")
        project.media = [saved]
        MediaTrimmer.updateStreams([saved.id: streams], in: &project)
        let actual = try XCTUnwrap(project.media[0].audioStreams)
        XCTAssertEqual(actual.map(\.trackID), [9, 10])
        XCTAssertEqual(actual.map(\.index), [0, 1])
        XCTAssertEqual(actual.map(\.name), ["Game", "Host mic"])
        XCTAssertEqual(actual.map(\.duration), [saved.duration, copied[1].duration])
    }
}
