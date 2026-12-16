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

    func testClosingWordStaysOnEachRepeatedTrimThroughStyleAndTimingChanges() throws {
        let style = try XCTUnwrap(CaptionStyle.presets.first { $0.id == "clean" }).style
        for rate in [FrameRate.fps30, .ntsc30, .fps60] {
            let frame = rate.frame, end = rate.time(ofFrame: 60), trim = rate.time(ofFrame: 24)
            let item = MediaItem(name: "Voice", kind: .audio, fileName: "voice.m4a", duration: end + trim, hasAudio: true)
            let short = frame.scaled(by: 0.1)
            let word = TranscriptWord(text: "Last.", start: trim + end - short, duration: short)
            let file = Transcript(mediaID: item.id, locale: "en", words: [word])
            var p = Project(name: "Repeated trim", settings: ProjectSettings(frameRate: rate))
            p.media = [item]
            p.tracks = [Track(kind: .audio, name: "Audio", clips: [
                Clip(mediaID: item.id, start: .zero, duration: end, sourceStart: trim),
                Clip(mediaID: item.id, start: end, duration: end, sourceStart: trim)
            ])]
            let words = Project.captionWords(CaptionTranscript.words(p, files: [item.id: file]))
            let raw = Project.timedCaptionLines(words, style: style, frameRate: rate)
            try CaptionTimelineBounds.add(CaptionTimelineBounds.fit(raw, in: p), style: style, to: &p)
            let id = try XCTUnwrap(p.captionTracks.first?.id)
            func verify() throws {
                let clips = try XCTUnwrap(p.track(id)).clips
                XCTAssertEqual(clips.map(\.range), [end, end + end].map { TimeRange(start: $0 - frame, end: $0) })
                for clip in clips {
                    let title = try XCTUnwrap(clip.title)
                    XCTAssertEqual(title.text, "Last.")
                    XCTAssertEqual(title.layout(at: .zero, clipDuration: frame).opacity, 1)
                }
                XCTAssertEqual(p.duration, end + end)
                XCTAssertEqual(p.tracks.count, 2)
                XCTAssertTrue(p.problems().isEmpty)
            }
            try verify()
            try p.restyleCaptions(trackID: id, style: style)
            CaptionTimelineBounds.ensureVisible(trackID: id, in: &p)
            try verify()
            for keep in [true, false] {
                let preview = CaptionTimingPreview(.init(project: p, trackID: id, style: style))
                try preview.apply(to: &p, keepLooks: keep)
                try verify()
            }
        }
    }

    func testUnrelatedAudioEndDoesNotShortenAnOrdinaryLine() {
        var p = Project(name: "Background audio")
        let rate = p.settings.frameRate, end = rate.time(ofFrame: 60)
        let item = MediaItem(name: "Voice", kind: .audio, fileName: "voice.m4a", duration: end + end, hasAudio: true)
        p.media = [item]
        p.tracks = [
            Track(kind: .audio, name: "Voice", clips: [Clip(mediaID: item.id, start: .zero, duration: end + end)]),
            Track(kind: .audio, name: "Bed", clips: [Clip(mediaID: item.id, start: .zero, duration: end)])
        ]
        let length = rate.time(ofFrame: 5)
        let word = TranscribedWord(text: "Hi.", start: end - length, duration: length)
        let raw = Project.timedCaptionLines([word], frameRate: rate)
        XCTAssertTrue(raw[0].range.end > end)
        XCTAssertEqual(CaptionTimelineBounds.fit(raw, in: p), raw)
    }

    func testTrimmedAndSplitOneFrameCaptionsMatchSubtitleTextWithoutChangingTheCut() throws {
        let style = try XCTUnwrap(CaptionStyle.presets.first { $0.id == "clean" }).style
        for rate in [FrameRate.fps24, .ntsc30, .fps60] {
            let duration = rate.time(ofFrame: 30), start = duration - rate.frame
            let word = TranscribedWord(text: "s*****", start: .zero, duration: duration, speaker: 2)
            let line = TimedCaption(text: word.text, range: TimeRange(start: .zero, duration: duration), words: [word])
            var original = Project(name: "Last frame", settings: ProjectSettings(frameRate: rate))
            try CaptionTimelineBounds.add([line], style: style, to: &original)
            let full = try XCTUnwrap(original.captionTracks.first?.clips.first)
            XCTAssertEqual(CaptionTimelineBounds.drawingTitle(for: full, frame: rate.frame), full.title)
            for split in [true, false] {
                var edited = original
                if split { _ = try edited.split(full.id, at: start) }
                else { _ = try edited.trimStart(full.id, to: start) }
                let reopened = try ProjectFile.decode(ProjectFile.encode(edited))
                let clip = try XCTUnwrap(reopened.captionTracks.first?.clips.last)
                let title = try XCTUnwrap(clip.title)
                XCTAssertEqual(clip.duration, rate.frame)
                XCTAssertEqual(title.layout(at: .zero, clipDuration: clip.duration, wordClockOffset: clip.sourceStart).opacity, 0)
                let drawn = try XCTUnwrap(CaptionTimelineBounds.drawingTitle(for: clip, frame: rate.frame))
                XCTAssertEqual(drawn.layout(at: .zero, clipDuration: clip.duration, wordClockOffset: clip.sourceStart).opacity, 1)
                XCTAssertEqual(drawn.text, "s*****")
                XCTAssertEqual(drawn.words, title.words)
                XCTAssertEqual(CaptionExport.cues(in: reopened, trackID: nil, window: clip.range).map(\.text), [drawn.text])
                XCTAssertEqual(reopened.clip(clip.id)?.title, title)
            }
        }
    }

    func testOneFrameWordSnapHonoursTheSourceClockAndNeverPullsTextAcrossACut() throws {
        let frame = FrameRate.ntsc30.frame, offset = Time(seconds: 1)
        let half = frame.scaled(by: 0.5)
        var title = TitleContent(text: "Yes. Later.")
        title.animation.inStyle = .wordSnap
        title.words = [TitleWord(text: "Yes.", start: offset + half, duration: half, speaker: 1),
                       TitleWord(text: "Later.", start: offset + frame, duration: frame, speaker: 2)]
        var clip = Clip(mediaID: UUID(), start: Time(seconds: 3), duration: frame, sourceStart: offset, title: title)
        let drawing = try XCTUnwrap(CaptionTimelineBounds.drawingTitle(for: clip, frame: frame))
        XCTAssertEqual(drawing.animation, title.animation)
        XCTAssertEqual(drawing.words.map(\.start), [offset, offset + frame])
        XCTAssertEqual(drawing.words[0].duration, frame)
        XCTAssertEqual(drawing.layout(at: .zero, clipDuration: frame, wordClockOffset: offset).words.map(\.opacity), [1, 0])
        XCTAssertEqual(clip.title, title)
        clip.graphic = GraphicContent(shapes: [GraphicShape(kind: .rectangle)])
        XCTAssertEqual(CaptionTimelineBounds.drawingTitle(for: clip, frame: frame), title)
        clip.graphic = nil
        clip.title?.words = []
        clip.title?.animation.inStyle = .fade
        XCTAssertEqual(CaptionTimelineBounds.drawingTitle(for: clip, frame: frame), clip.title)
    }
}
