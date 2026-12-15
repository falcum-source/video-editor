import EditorCore
import XCTest
@testable import Editor

final class CaptionTimelineBoundsTests: XCTestCase {
    func testMinimumReadingTimeCannotLengthenTheTimeline() throws {
        for rate in [FrameRate.fps60, .ntsc30] {
            let end = rate.floor(Time(seconds: 56.67))
            let first = TranscribedWord(text: "Early.", start: .zero, duration: rate.frame)
            let last = TranscribedWord(text: "Late.", start: end - rate.time(ofFrame: 3), duration: rate.frame)
            let lines = Project.timedCaptionLines([first, last], frameRate: rate)
            XCTAssertGreaterThan(try XCTUnwrap(lines.last).range.end, end)
            let bounded = CaptionTimelineBounds.fit(lines, duration: Time(seconds: 56.67), rate: rate)
            XCTAssertEqual(bounded.first, lines.first)
            XCTAssertEqual(bounded.last?.range.end, end)
            XCTAssertEqual(bounded.last?.words, [last])
            XCTAssertEqual(CaptionTimelineBounds.fit(bounded, duration: end, rate: rate), bounded)
        }
    }

    func testWordsRoundingPastTheCutShareAVisibleFinalFrame() throws {
        var p = Project(name: "Closing words")
        let rate = p.settings.frameRate
        let end = rate.time(ofFrame: 60)
        let short = rate.frame.scaled(by: 0.1)
        let words = [
            TranscribedWord(text: "First.", start: end - rate.time(ofFrame: 4), duration: short),
            TranscribedWord(text: "Yes.", start: end - short - short, duration: short, speaker: 1),
            TranscribedWord(text: "No.", start: end - short, duration: short, speaker: 2)
        ]
        let style = try XCTUnwrap(CaptionStyle.presets.first { $0.id == "clean" }).style
        let lines = Project.timedCaptionLines(words, style: style, frameRate: rate)
        let bounded = CaptionTimelineBounds.fit(lines, duration: end, rate: rate)
        XCTAssertEqual(bounded.count, 2)
        XCTAssertEqual(bounded.first?.range.end, end - rate.frame)
        XCTAssertEqual(bounded.last?.text, "Yes. No.")
        XCTAssertEqual(bounded.flatMap(\.words), words)
        try CaptionTimelineBounds.add(bounded, style: style, to: &p)
        XCTAssertEqual(p.duration, end)
        let clip = try XCTUnwrap(p.captionTracks.first?.clips.last)
        XCTAssertEqual(clip.duration, rate.frame)
        let title = try XCTUnwrap(clip.title)
        XCTAssertEqual(title.layout(at: .zero, clipDuration: rate.frame).opacity, 1)
        XCTAssertEqual(title.words.map(\.speaker), [1, 2])
        XCTAssertTrue(p.problems().isEmpty)
    }
}
