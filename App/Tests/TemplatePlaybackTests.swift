import EditorCore
import XCTest
@testable import Editor

final class TemplatePlaybackTests: XCTestCase {
    func testPauseScrubAndReplayUseElapsedTimeWithoutMovingTheEdit() {
        var clock = TemplatePlayback()
        XCTAssertFalse(clock.playing)
        XCTAssertEqual(clock.progress, 0.5)
        clock.toggle()
        XCTAssertEqual(clock.progress, 0)
        clock.advance(from: 0, elapsed: 1.5, length: 5)
        XCTAssertEqual(clock.progress, 0.3)
        clock.toggle()
        clock.advance(from: 0, elapsed: 3, length: 5)
        XCTAssertEqual(clock.progress, 0.3)
        clock.scrub(0.75)
        clock.toggle()
        let resumed = clock.progress
        clock.advance(from: resumed, elapsed: 0.25, length: 5)
        XCTAssertEqual(clock.progress, 0.8, accuracy: 1e-8)
        clock.advance(from: resumed, elapsed: 2, length: 5)
        XCTAssertEqual(clock, TemplatePlayback())
        clock.scrub(1.2)
        clock.scrub(.nan)
        XCTAssertEqual(clock.progress, 1)
        clock.toggle()
        XCTAssertEqual(clock.progress, 0)
    }

    func testDurationMatchesInsertedTemplateAtFractionalFramesAndNearEnd() throws {
        for rate in [FrameRate.fps30, .ntsc30, .ntsc60] {
            for time in [Time(seconds: 1.43), Time(seconds: 11.45)] {
                for choice in [Time?.none, Time.zero, Time(seconds: 3.3)] {
                    var p = Project(name: "Preview")
                    p.settings.frameRate = rate
                    let track = try XCTUnwrap(p.videoTracks.first)
                    try p.insertTitle(TitleContent(text: "Main"), inTrack: track.id, at: .zero, duration: Time(seconds: 12))
                    let expected = TemplatePlayback.duration(choice, rate: rate, at: time, end: p.duration)
                    let ids = try p.addTemplate(.countUpTimer, at: time, duration: choice)
                    XCTAssertFalse(ids.isEmpty)
                    XCTAssertTrue(ids.allSatisfy { p.clip($0)?.duration == expected })
                }
            }
        }
    }
}
