import EditorCore
import XCTest
@testable import Editor

final class OptimizedStreamTests: XCTestCase {
    func testEachStreamKeepsItsStartAndTailWithinAudioPadding() {
        let game = TimeRange(start: .zero, duration: Time(seconds: 2))
        let mic = TimeRange(start: Time(seconds: 0.25), end: Time(seconds: 4))
        let source = [game, mic]
        XCTAssertTrue(MediaOptimizer.matchesTiming([], output: []))
        XCTAssertTrue(MediaOptimizer.matchesTiming(source, output: [
            game, TimeRange(start: Time(seconds: 0.23), end: Time(seconds: 4.02))
        ]))
        XCTAssertFalse(MediaOptimizer.matchesTiming(source, output: [game]))
        XCTAssertFalse(MediaOptimizer.matchesTiming(source, output: [game, TimeRange(start: mic.start, end: game.end)]))
        XCTAssertFalse(MediaOptimizer.matchesTiming(source, output: [game, TimeRange(start: .zero, duration: mic.duration)]))
        XCTAssertFalse(MediaOptimizer.matchesTiming(source, output: [game, TimeRange(start: .zero, end: mic.end)]))
    }

    func testRemuxRebindsOnlyTheIDsOfVerifiedStreams() throws {
        let saved = [
            MediaAudioStream(index: 0, trackID: 16, channels: 2, name: "Game"),
            MediaAudioStream(index: 1, trackID: 19, channels: 1, name: "Mic", language: "en", enabled: false)
        ]
        XCTAssertTrue(MediaOptimizer.matchesSource(saved, ids: [16, 19]))
        XCTAssertFalse(MediaOptimizer.matchesSource(saved, ids: [19, 16]))
        XCTAssertFalse(MediaOptimizer.matchesSource(saved, ids: [16]))
        XCTAssertEqual(MediaOptimizer.trackNames(saved), ["Game", "Mic"])
        var output = [MediaAudioStream(index: 0, trackID: 2, name: "Game"),
                      MediaAudioStream(index: 1, trackID: 3, name: "Mic")]
        var expected = saved
        expected[0].trackID = 2
        expected[1].trackID = 3
        XCTAssertEqual(MediaOptimizer.verifiedStreams(saved, output: output), expected)
        XCTAssertNil(MediaOptimizer.verifiedStreams(saved, output: [output[0]]))
        output[1].trackID = 2
        XCTAssertNil(MediaOptimizer.verifiedStreams(saved, output: output))
        output[1].trackID = 3
        output[0].name = "Mic"
        output[1].name = "Game"
        XCTAssertNil(MediaOptimizer.verifiedStreams(saved, output: output))
        output[0].name = nil
        output[1].name = nil
        XCTAssertNil(MediaOptimizer.verifiedStreams(saved, output: output))
    }

    func testSingleStreamDoesNotRequireANameAndDuplicatesGetDistinctLabels() throws {
        let mic = MediaAudioStream(index: 0, trackID: 7, name: "Mic")
        let second = MediaAudioStream(index: 1, trackID: 9, name: "Mic")
        XCTAssertEqual(MediaOptimizer.trackNames([mic, second]), ["Track 1", "Track 2"])
        XCTAssertTrue(MediaOptimizer.trackNames([mic]).isEmpty)
        XCTAssertTrue(MediaOptimizer.matchesSource([mic], ids: [7]))
        XCTAssertFalse(MediaOptimizer.matchesSource([mic], ids: [5]))
        let copied = try XCTUnwrap(MediaOptimizer.verifiedStreams([mic], output: [MediaAudioStream(index: 0, trackID: 2)]))
        XCTAssertEqual(copied, [MediaAudioStream(index: 0, trackID: 2, name: "Mic")])
        XCTAssertTrue(MediaOptimizer.matchesSource([], ids: []))
        XCTAssertEqual(MediaOptimizer.verifiedStreams([], output: []), [])
    }
}
