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

    func testRepeatedRegroupingInSequenceOnlyRemovesObsoleteTitleMedia() throws {
        var p = Project(name: "Main")
        let sequence = try p.newSequence(name: "Recording")
        var view = try XCTUnwrap(p.focused(on: sequence))
        let lines = ["Main", "Other", "Notes", "Marks", "Renamed", "Obsolete"].enumerated().map {
            (text: $0.element, range: TimeRange(start: Time(seconds: Double($0.offset)), duration: Time(seconds: 1)))
        }
        let id = try view.addCaptions(lines)
        let clips = try XCTUnwrap(view.track(id)).clips
        p.absorb(view)
        // The same title is used in Main, another sequence or the panel.
        p.tracks.insert(Track(kind: .video, name: "Copy", clips: [
            Clip(mediaID: clips[0].mediaID, start: .zero, duration: clips[0].duration, title: clips[0].title)
        ]), at: 0)
        let other = try p.newSequence(name: "Other")
        var copy = try XCTUnwrap(p.focused(on: other))
        copy.tracks[0].clips = [Clip(mediaID: clips[1].mediaID, start: .zero, duration: clips[1].duration, title: clips[1].title)]
        p.absorb(copy)
        let bin = Bin(name: "Keep")
        var entry = PanelEntry(id: clips[2].mediaID)
        entry.bin = bin.id
        entry.notes = "Approved"
        p.panel.bins = [bin]
        p.panel.entries = [entry]
        p.sourceMarks = [SourceMarks(mediaID: clips[3].mediaID, inPoint: .zero)]
        let index = try XCTUnwrap(p.media.firstIndex { $0.id == clips[4].mediaID })
        p.media[index].name = "Keep this name"
        p.media.append(MediaItem(name: "Unrelated", kind: .title, fileName: "", duration: .zero))
        let before = p
        let protected = before.media.filter { $0.id != clips[5].mediaID }
        for _ in 0..<5 {
            let current = try XCTUnwrap(p.focused(on: sequence))
            let preview = CaptionTimingPreview(.init(project: current, trackID: id, style: CaptionStyle().withMode(.singleWord)))
            try preview.apply(to: &p, keepLooks: true)
            let replacement = try XCTUnwrap(p.focused(on: sequence)?.track(id)).clips
            XCTAssertEqual(replacement.count, lines.count)
            let ids = Set(replacement.map(\.mediaID))
            XCTAssertEqual(p.media.filter { !ids.contains($0.id) }, protected)
            XCTAssertEqual(p.tracks, before.tracks)
            XCTAssertEqual(p.nestedSequence(other), before.nestedSequence(other))
            XCTAssertEqual(p.panel, before.panel)
            XCTAssertEqual(p.sourceMarks, before.sourceMarks)
            XCTAssertTrue(p.problems().isEmpty, "\(p.problems())")
        }
    }

    func testEqualTrimmedWordStartsKeepDistinctPositions() throws {
        var p = Project(name: "Trim")
        let lines = ["First", "Second"].enumerated().map { index, text in
            TimedCaption(text: text, range: TimeRange(start: Time(seconds: Double(index)), duration: Time(seconds: 1)),
                         words: [TranscribedWord(text: text, start: Time(seconds: 1), duration: Time(seconds: 0.3))])
        }
        let id = try p.addCaptions(timed: lines)
        let index = try XCTUnwrap(p.tracks.firstIndex { $0.id == id })
        p.tracks[index].clips[0].transform.x = -0.25
        p.tracks[index].clips[1].transform.x = 0.25
        let preview = CaptionTimingPreview(.init(project: p, trackID: id, style: CaptionStyle().withMode(.singleWord)))
        try preview.apply(to: &p, keepLooks: true)
        XCTAssertEqual(p.tracks[index].clips.map { $0.transform.x }, [-0.25, 0.25])
    }
}
