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
                    let end = p.duration
                    let ids = try p.addTemplate(.countUpTimer, at: time, duration: choice ?? expected)
                    if choice == nil {
                        XCTAssertEqual(expected, end - rate.snap(time))
                        XCTAssertEqual(p.duration, end)
                    }
                    XCTAssertFalse(ids.isEmpty)
                    XCTAssertTrue(ids.allSatisfy { p.clip($0)?.duration == expected })
                }
            }
        }
    }

    func testLoopAndStepStayOnTheProjectFrame() {
        for rate in [FrameRate.fps30, .ntsc30, .ntsc60] {
            var clock = TemplatePlayback()
            let duration = rate.frame.scaled(by: 240)
            clock.toggle()
            clock.advance(from: 0.125, elapsed: 3.125 * duration.seconds, length: duration.seconds, loop: true)
            XCTAssertTrue(clock.playing)
            XCTAssertEqual(clock.progress, 0.25, accuracy: 1e-10)
            clock.step(1, duration: duration, rate: rate)
            XCTAssertFalse(clock.playing)
            XCTAssertEqual(duration.scaled(by: clock.progress), rate.frame.scaled(by: 61))
            clock.scrub(1)
            clock.step(-1, duration: duration, rate: rate)
            XCTAssertEqual(duration.scaled(by: clock.progress), rate.frame.scaled(by: 238))
            clock.step(1, duration: duration, rate: rate)
            clock.step(1, duration: duration, rate: rate)
            XCTAssertEqual(duration.scaled(by: clock.progress), duration - rate.frame)
            clock.step(-250, duration: duration, rate: rate)
            XCTAssertEqual(clock.progress, 0)
            XCTAssertEqual(TemplatePlayback.duration(nil, rate: rate, at: duration, end: duration),
                           rate.floor(Project.stillDuration))
        }
    }

    func testSafeGuidesLeaveRoomForPortraitControls() {
        let wide = TemplateBackdrop.safeArea(in: CGSize(width: 1920, height: 1080))
        let tall = TemplateBackdrop.safeArea(in: CGSize(width: 1080, height: 1920))
        let square = TemplateBackdrop.safeArea(in: CGSize(width: 1080, height: 1080))
        XCTAssertEqual(tall.minX, wide.minX, accuracy: 0.01)
        XCTAssertEqual(tall.minY, 216, accuracy: 0.01)
        XCTAssertEqual(tall.maxY, 1466.4, accuracy: 0.01)
        XCTAssertEqual(square.minY, wide.minY, accuracy: 0.01)
        XCTAssertEqual(square.maxY, wide.maxY, accuracy: 0.01)
        XCTAssertEqual(TemplateBackdrop.safeArea(in: .zero), .zero)
    }

    func testFavoriteKeysRemainDistinctAndKeepNewerPresets() {
        let initial = "creator.future"
        let one = TemplateFavorites(initial).toggling(.creator(.chapter))
        let both = TemplateFavorites(one).toggling(.graphic(.chapterHeader))
        XCTAssertTrue(TemplateFavorites(both).contains(.creator(.chapter)))
        XCTAssertTrue(TemplateFavorites(both).contains(.graphic(.chapterHeader)))
        let last = TemplateFavorites(both).toggling(.creator(.chapter))
        XCTAssertFalse(TemplateFavorites(last).contains(.creator(.chapter)))
        XCTAssertEqual(TemplateFavorites(last).toggling(.graphic(.chapterHeader)), initial)
    }
}
