import XCTest
@testable import EditorCore

/// Subtitles (SRT, WebVTT, transcript, tx3g), chapters, stills and animated-picture settings.
final class ExportExtrasTests: XCTestCase {
    /// A 20-second video with captions "Hello there." (1–3 s) and "How are\nyou?" (3.5–6 s).
    private func captioned() throws -> (Project, UUID) {
        var (p, video, _, _, v1, _) = makeProject()
        p.settings.frameRate = .fps30
        try p.append(media: video, toTrack: v1)
        try p.append(media: video, toTrack: v1)
        let id = try p.addCaptions([(text: "Hello there.", range: TimeRange(start: s(1), end: s(3))),
                                    (text: "How are\nyou?", range: TimeRange(start: s(3.5), end: s(6)))])
        return (p, id)
    }

    // MARK: Subtitles

    func testSRT() throws {
        let (p, _) = try captioned()
        XCTAssertEqual(p.subtitleText(format: .srt), """
        1
        00:00:01,000 --> 00:00:03,000
        Hello there.

        2
        00:00:03,500 --> 00:00:06,000
        How are
        you?


        """)
    }

    func testWebVTT() throws {
        let (p, _) = try captioned()
        XCTAssertEqual(p.subtitleText(format: .webVTT), """
        WEBVTT

        1
        00:00:01.000 --> 00:00:03.000
        Hello there.

        2
        00:00:03.500 --> 00:00:06.000
        How are
        you?


        """)
    }

    func testTimestamps() {
        XCTAssertEqual(SubtitleWriter.timestamp(0, separator: ","), "00:00:00,000")
        XCTAssertEqual(SubtitleWriter.timestamp(3_723_004, separator: "."), "01:02:03.004")
        XCTAssertEqual(SubtitleWriter.timestamp(100 * 3_600_000, separator: ","), "100:00:00,000")
        XCTAssertEqual(SubtitleWriter.timestamp(-5, separator: ","), "00:00:00,000")
        // NTSC frames round to the nearest millisecond; a cue keeps at least 1 ms.
        let frame = FrameRate.ntsc30.frame
        let ms = SubtitleWriter.milliseconds(TimeRange(start: frame, duration: frame))
        XCTAssertEqual(ms.0, 33); XCTAssertEqual(ms.1, 67)
        let tiny = SubtitleWriter.milliseconds(TimeRange(start: s(1), duration: Time(flicks: 10)))
        XCTAssertEqual(tiny.1, tiny.0 + 1)
    }

    func testEscapingAndBlankLines() {
        let cue = SubtitleCue(text: SubtitleWriter.cleanLines("a < b && c > d\r\n\r\n\tnext  "),
                              range: TimeRange(start: .zero, end: s(1)))
        XCTAssertEqual(cue.text, "a < b && c > d\nnext")
        // WebVTT always escapes; plain SRT keeps the text.
        XCTAssertTrue(SubtitleWriter.webVTT([cue]).contains("a &lt; b &amp;&amp; c &gt; d\nnext\n"))
        XCTAssertTrue(SubtitleWriter.srt([cue]).contains("a < b && c > d\nnext\n"))
        // "-->" can't appear in a WebVTT cue's text.
        let arrow = SubtitleCue(text: "x --> y", range: TimeRange(start: .zero, end: s(1)))
        XCTAssertEqual(SubtitleWriter.webVTT([arrow]).components(separatedBy: "-->").count, 2)
    }

    func testStyling() throws {
        var (p, id) = try captioned()
        let t = try XCTUnwrap(p.tracks.firstIndex { $0.id == id })
        p.tracks[t].clips[0].title?.text = "Hello THERE!"
        p.tracks[t].clips[0].title?.color = RGBA(1, 0.8, 0)
        p.tracks[t].clips[0].title?.uppercase = true
        let options = SubtitleOptions(keepStyling: true)
        let srt = p.subtitleText(format: .srt, options: options)
        XCTAssertTrue(srt.contains("<font color=\"#FFCC00\">HELLO <b>THERE!</b></font>"), srt)
        let vtt = p.subtitleText(format: .webVTT, options: options)
        XCTAssertTrue(vtt.contains("STYLE\n::cue(.cffcc00) { color: #FFCC00; }"), vtt)
        XCTAssertTrue(vtt.contains("00:00:01.000 --> 00:00:03.000 line:88% align:center\n<c.cffcc00>HELLO <b>THERE!</b></c>"), vtt)
        // Stripped: as typed, no tags.
        XCTAssertTrue(p.subtitleText(format: .srt).contains("\nHello THERE!\n"))
    }

    func testRangeCutsAndShifts() throws {
        let (p, _) = try captioned()
        let cues = p.subtitleCues(SubtitleOptions(range: .range(TimeRange(start: s(2), end: s(5)))))
        XCTAssertEqual(cues.map(\.range), [TimeRange(start: .zero, end: s(1)), TimeRange(start: s(1.5), end: s(3))])
        let shifted = p.subtitleCues(SubtitleOptions(range: .range(TimeRange(start: s(2), end: s(5))), offset: s(10)))
        XCTAssertEqual(shifted.first?.range.start, s(10))
        // Nothing in the range.
        XCTAssertTrue(p.subtitleCues(SubtitleOptions(range: .range(TimeRange(start: s(7), end: s(9))))).isEmpty)
    }

    func testTrackChoice() throws {
        var (p, first) = try captioned()
        let second = try p.addCaptions([(text: "Bonjour", range: TimeRange(start: s(1), end: s(2)))])
        XCTAssertEqual(p.captionTracks.map(\.id), [second, first])   // top first
        XCTAssertEqual(p.subtitleCues().map(\.text), ["Bonjour"])
        XCTAssertEqual(p.subtitleCues(SubtitleOptions(trackID: first)).count, 2)
        XCTAssertTrue(p.subtitleCues(SubtitleOptions(trackID: UUID())).isEmpty)
        // A track renamed by the user can still be chosen by id.
        let t = try XCTUnwrap(p.tracks.firstIndex { $0.id == first })
        p.tracks[t].name = "English"
        XCTAssertFalse(p.tracks[t].isCaptions)
        XCTAssertTrue(p.subtitleSourceTracks.contains { $0.id == first })
        XCTAssertEqual(p.subtitleCues(SubtitleOptions(trackID: first)).count, 2)
    }

    func testTranscript() {
        let cues = [("One two", 0.0, 1.0), ("three.", 1.2, 2.0), ("Four\nfive", 5.0, 6.0)].map {
            SubtitleCue(text: $0.0, range: TimeRange(start: s($0.1), end: s($0.2)))
        }
        XCTAssertEqual(SubtitleWriter.transcript(cues), "One two three.\n\nFour five\n")
        XCTAssertEqual(SubtitleWriter.transcript([]), "")
    }

    func testHidingCaptions() throws {
        let (p, id) = try captioned()
        let hidden = p.hidingCaptions()
        XCTAssertEqual(hidden.tracks.first { $0.id == id }?.hidden, true)
        XCTAssertEqual(hidden.tracks.filter(\.hidden).count, 1)
        XCTAssertEqual(hidden.problems(), [])
    }

    // MARK: Timed text (tx3g)

    func testTimedTextSamplesCoverTheWindow() {
        let window = TimeRange(start: s(0), end: s(10))
        let samples = TimedText.samples([(text: "a", range: TimeRange(start: s(1), end: s(4))),
                                         (text: "b", range: TimeRange(start: s(3), end: s(5))),
                                         (text: "c", range: TimeRange(start: s(9), end: s(12)))], window: window)
        XCTAssertEqual(samples.map(\.text), ["", "a", "b", "", "c"])
        XCTAssertEqual(samples.first?.range.start, window.start)
        XCTAssertEqual(samples.last?.range.end, window.end)
        for (a, b) in zip(samples, samples.dropFirst()) { XCTAssertEqual(a.range.end, b.range.start) }
        XCTAssertEqual(samples[1].range.end, s(3))   // cut where "b" starts
        XCTAssertEqual(TimedText.samples([], window: window).map(\.text), [""])
        XCTAssertTrue(TimedText.samples([], window: TimeRange(start: s(1), duration: .zero)).isEmpty)
    }

    func testTimedTextBytes() {
        XCTAssertEqual(TimedText.sampleData(""), [0, 0])
        XCTAssertEqual(TimedText.sampleData("hé"), [0, 3, 0x68, 0xC3, 0xA9])
        let long = String(repeating: "é", count: 40_000)   // 80 000 bytes
        let data = TimedText.sampleData(long)
        XCTAssertEqual(Int(data[0]) << 8 | Int(data[1]), data.count - 2)
        XCTAssertEqual((data.count - 2) % 2, 0)   // cut on a character
        let d = TimedText.sampleDescription(width: 1920, height: 1080)
        XCTAssertEqual(Int(d[0]) << 24 | Int(d[1]) << 16 | Int(d[2]) << 8 | Int(d[3]), d.count)
        XCTAssertEqual(String(decoding: d[4..<8], as: UTF8.self), "tx3g")
        XCTAssertEqual(String(decoding: d[d.count - 19..<d.count - 15], as: UTF8.self), "ftab")
        XCTAssertEqual(d.count, 8 + 8 + 4 + 2 + 4 + 8 + 12 + 8 + 2 + 2 + 1 + 10)
    }

    // MARK: Chapters

    private func marked(_ times: [(Double, String)], length: Double = 120) throws -> Project {
        var (p, _, _, image, v1, _) = makeProject()
        p.settings.frameRate = .fps30
        try p.append(media: image, toTrack: v1)
        let t = try XCTUnwrap(p.tracks.firstIndex { $0.id == v1 })
        p.tracks[t].clips[0].duration = s(length)
        for (time, name) in times { _ = p.addMarker(at: s(time), name: name) }
        return p
    }

    func testYouTubeChapters() throws {
        let p = try marked([(0, "Intro"), (65, "Setup"), (30.6, "Unboxing")])
        let result = p.youTubeChapters()
        XCTAssertEqual(result.text, "00:00 Intro\n00:30 Unboxing\n01:05 Setup")
        XCTAssertEqual(result.warnings, [])
    }

    func testYouTubeChapterWarnings() throws {
        let p = try marked([(5, "A"), (12, ""), (40, "Line\nbreak")], length: 45)
        let result = p.youTubeChapters()
        XCTAssertEqual(result.text, "00:00 Intro\n00:05 A\n00:12 Chapter 2\n00:40 Line break")
        XCTAssertEqual(result.warnings, [.addedStart, .tooShort(title: "Intro", seconds: 5),
                                         .tooShort(title: "A", seconds: 7), .tooShort(title: "Line break", seconds: 5)])
        XCTAssertEqual(try marked([]).youTubeChapters().warnings, [.noMarkers])
        XCTAssertEqual(try marked([(0.5, "Only")]).youTubeChapters().warnings, [.tooFew(count: 1)])
        XCTAssertFalse(ChapterWarning.tooFew(count: 2).message.isEmpty)
    }

    func testChaptersInARangeAndLongVideos() throws {
        let p = try marked([(10, "A"), (20, "B"), (3700, "C")], length: 4000)
        let ranged = p.chapters(range: .range(TimeRange(start: s(15), end: s(100))))
        XCTAssertEqual(ranged, [Chapter(start: s(5), title: "B")])
        XCTAssertTrue(p.youTubeChapters().text.hasSuffix("1:01:40 C"))
        XCTAssertTrue(p.youTubeChapters().text.hasPrefix("0:00:00 Intro"))
    }

    func testChapterSamples() throws {
        let p = try marked([(10, "A"), (20, "B")], length: 30)
        let window = TimeRange(start: .zero, end: s(30))
        let samples = p.chapterSamples(window: window)
        XCTAssertEqual(samples.map(\.text), ["Intro", "A", "B"])
        XCTAssertEqual(samples.last?.range.end, s(30))
        XCTAssertTrue(try marked([]).chapterSamples(window: window).isEmpty)
    }

    // MARK: Settings

    func testOldExportSettingsDecode() throws {
        let old = ExportSettings(codec: .hevc, loudnessTarget: nil)
        var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        for key in ["includeCaptions", "embedSubtitles", "subtitleTrackID", "embedChapters", "loudnessTarget"] {
            json.removeValue(forKey: key)
        }
        let decoded = try JSONDecoder().decode(ExportSettings.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(decoded, old)
        XCTAssertTrue(decoded.includeCaptions)
        XCTAssertFalse(decoded.embedSubtitles)
        // New fields round-trip.
        let new = ExportSettings(includeCaptions: false, embedSubtitles: true, subtitleTrackID: UUID(), embedChapters: true)
        XCTAssertEqual(try JSONDecoder().decode(ExportSettings.self, from: JSONEncoder().encode(new)), new)
    }

    func testStillSettings() {
        let project = ProjectSettings(width: 1920, height: 1080)
        XCTAssertEqual(StillExportSettings().size(for: project).width, 1920)
        let small = StillExportSettings(resolution: .custom(width: 640, height: 0)).size(for: project)
        XCTAssertEqual([small.width, small.height], [640, 360])
        XCTAssertEqual(StillExportSettings(quality: 7).clampedQuality, 1)
        XCTAssertEqual(StillImageFormat.jpeg.fileExtension, "jpg")
    }

    func testFrameSequenceTimes() throws {
        let p = try marked([], length: 25)
        let times = FrameSequenceSettings(interval: 10).times(in: p)
        XCTAssertEqual(times, [s(0), s(10), s(20)])
        // A tiny interval is at least a frame, and never more than the limit.
        let dense = FrameSequenceSettings(interval: 0).times(in: p)
        XCTAssertEqual(dense, [s(0), s(10), s(20)])   // 0 means the default 10 s
        let frames = FrameSequenceSettings(interval: 0.001).times(in: try marked([], length: 40))
        XCTAssertEqual(frames.count, FrameSequenceSettings.maxFrames)
        XCTAssertEqual(frames[1], FrameRate.fps30.frame)
        // NTSC: every picture on a frame.
        var ntsc = p; ntsc.settings.frameRate = .ntsc30
        for t in FrameSequenceSettings(interval: 1.5).times(in: ntsc) { XCTAssertEqual(FrameRate.ntsc30.floor(t), t) }
    }

    func testAnimatedFrames() throws {
        let p = try marked([], length: 2)
        let gif = AnimatedExportSettings(format: .gif, fps: 15)
        let frames = gif.frames(in: p)
        XCTAssertEqual(frames.count, 30)
        // Hundredths of a second that add up to the whole length.
        let total = frames.map(\.delay).reduce(0, +)
        XCTAssertEqual(total, 2, accuracy: 0.0051)
        XCTAssertTrue(frames.allSatisfy { abs($0.delay * 100 - ($0.delay * 100).rounded()) < 1e-9 })
        XCTAssertEqual(Set(frames.map { ($0.delay * 100).rounded() }), [6, 7])
        XCTAssertEqual(frames[1].time, s(1.0 / 15))
        // fps limits, size from the project's shape.
        XCTAssertEqual(AnimatedExportSettings(fps: 500).clampedFPS, 50)
        XCTAssertEqual(AnimatedExportSettings(fps: .nan).clampedFPS, 15)
        let size = AnimatedExportSettings(width: 480).size(for: ProjectSettings(width: 1080, height: 1920))
        XCTAssertEqual([size.width, size.height], [480, 853])
        XCTAssertGreaterThan(gif.estimatedFileSize(project: p), 0)
        XCTAssertLessThan(AnimatedExportSettings(colorQuality: .low, dithering: false).estimatedFileSize(project: p),
                          AnimatedExportSettings(colorQuality: .high).estimatedFileSize(project: p))
        // A range: frames start at its start.
        let ranged = AnimatedExportSettings(fps: 10, range: .range(TimeRange(start: s(1), end: s(1.5)))).frames(in: p)
        XCTAssertEqual(ranged.count, 5)
        XCTAssertEqual(ranged.first?.time, s(1))
    }
}
