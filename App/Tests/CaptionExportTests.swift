import EditorCore
import XCTest
@testable import Editor

final class CaptionExportTests: XCTestCase {
    func testTrimmedHiddenTrackOmitsDisabledTextOnBothClocks() throws {
        var p = Project(name: "Mix")
        let lines = ["Start", "Removed", "End"].enumerated().map {
            (text: $0.element, range: TimeRange(start: Time(seconds: Double($0.offset)), duration: Time(seconds: 1)))
        }
        let id = try p.addCaptions(lines)
        let i = try XCTUnwrap(p.tracks.firstIndex { $0.id == id })
        p.tracks[i].hidden = true
        p.tracks[i].clips[1].isEnabled = false
        let original = p
        let window = TimeRange(start: Time(seconds: 0.5), end: Time(seconds: 2.5))
        let embedded = CaptionExport.cues(in: p, trackID: id, window: window)
        XCTAssertEqual(embedded.map(\.text), ["Start", "End"])
        XCTAssertEqual(embedded.map(\.range), [
            TimeRange(start: window.start, end: Time(seconds: 1)), TimeRange(start: Time(seconds: 2), end: window.end)
        ])
        let file = CaptionExport.cues(in: p, options: SubtitleOptions(trackID: id, keepStyling: true, range: .range(window)))
        XCTAssertEqual(file.map(\.range), [
            TimeRange(start: .zero, end: Time(seconds: 0.5)), TimeRange(start: Time(seconds: 1.5), end: Time(seconds: 2))
        ])
        for format in [SubtitleFormat.srt, .webVTT, .plainText] {
            let text = SubtitleWriter.text(file, format: format)
            XCTAssertFalse(text.contains("Removed"))
            XCTAssertTrue(text.contains("Start"))
            XCTAssertTrue(text.contains("End"))
        }
        XCTAssertEqual(original, p)
    }

    func testAllDisabledDoesNotSubstitutePreviousTrack() throws {
        var p = Project(name: "Mix")
        let range = TimeRange(start: .zero, duration: Time(seconds: 2))
        let old = try p.addCaptions([(text: "Original", range: range)])
        let new = try p.addCaptions([(text: "Replacement", range: range)])
        let i = try XCTUnwrap(p.tracks.firstIndex { $0.id == new })
        p.tracks[i].clips[0].isEnabled = false
        XCTAssertEqual(p.captionTracks.first?.id, new)
        XCTAssertTrue(CaptionExport.cues(in: p, options: SubtitleOptions()).isEmpty)
        XCTAssertTrue(CaptionExport.cues(in: p, trackID: nil, window: range).isEmpty)
        XCTAssertEqual(CaptionExport.cues(in: p, trackID: old, window: range).map(\.text), ["Original"])
    }
}
