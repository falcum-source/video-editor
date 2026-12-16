import EditorCore
import XCTest
@testable import Editor

final class CaptionTimingPreviewTests: XCTestCase {
    func testOneWordPreviewMatchesRegroupingWithCorrectionAndLook() throws {
        var p = Project(name: "Speech", settings: ProjectSettings(frameRate: .ntsc30))
        let words = ["Last", "train", "home"].enumerated().map {
            TranscribedWord(text: $0.element, start: Time(seconds: Double($0.offset) / 2),
                            duration: Time(seconds: 0.4), speaker: 7)
        }
        let line = TimedCaption(text: "Last train home", range: TimeRange(start: .zero, end: Time(seconds: 2)), words: words)
        let id = try p.addCaptions(timed: [line])
        let i = try XCTUnwrap(p.tracks.firstIndex(where: { $0.id == id }))
        p.tracks[i].clips[0].title?.text = "First train\nhome"
        p.tracks[i].clips[0].title?.size = 0.11
        p.tracks[i].clips[0].transform.x = 0.19
        let style = CaptionStyle().withMode(.singleWord)
        let preview = CaptionTimingPreview(.init(project: p, trackID: id, style: style))
        XCTAssertNil(preview.issue)
        XCTAssertEqual(preview.estimated, 0)
        XCTAssertEqual(preview.lines.map(\.text), ["First", "train", "home"])
        try preview.apply(to: &p, keepLooks: true)
        let clips = try XCTUnwrap(p.track(id)).clips
        XCTAssertEqual(clips.map(\.range), preview.lines.map(\.range))
        XCTAssertEqual(clips.compactMap { $0.title?.text }, preview.lines.map(\.text))
        XCTAssertTrue(clips.allSatisfy { $0.title?.size == 0.11 && $0.transform.x == 0.19 && $0.title?.words.first?.speaker == 7 })
        XCTAssertTrue(p.problems().isEmpty)
    }

    func testWarnsAboutUntimedTextAndProtectsManualEdits() throws {
        var p = Project(name: "Speech")
        let id = try p.addCaptions([(text: "Hello world", range: TimeRange(start: .zero, end: Time(seconds: 2)))])
        let i = try XCTUnwrap(p.tracks.firstIndex(where: { $0.id == id }))
        func check() -> CaptionTimingPreview {
            CaptionTimingPreview(.init(project: p, trackID: id, style: CaptionStyle()))
        }
        XCTAssertEqual(check().estimated, 1)
        let preview = check()
        p.tracks[i].clips[0].name = "Custom caption"
        let edited = p
        XCTAssertNotNil(check().issue)
        XCTAssertThrowsError(try preview.apply(to: &p, keepLooks: true))
        XCTAssertEqual(p, edited)
        p.tracks[i].clips[0].name = nil
        p.tracks[i].locked = true
        XCTAssertNotNil(check().issue)
        p.tracks[i].locked = false
        p.tracks[i].clips[0].fadeIn = Time(seconds: 0.1)
        XCTAssertNotNil(check().issue)
        p.tracks[i].clips[0].fadeIn = .zero
        p.tracks[i].clips[0].title = nil
        XCTAssertNotNil(check().issue)
    }
}
