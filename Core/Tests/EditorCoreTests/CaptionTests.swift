import XCTest
@testable import EditorCore

final class CaptionTests: XCTestCase {
    /// Words said one after another, each `length` seconds with `gap` seconds between.
    func words(_ text: String, from start: Double = 0, length: Double = 0.3, gap: Double = 0.1) -> [TranscribedWord] {
        var at = start
        return text.split(separator: " ").map { word in
            defer { at += length + gap }
            return TranscribedWord(text: String(word), start: s(at), duration: s(length), confidence: 0.9)
        }
    }

    func assertWellFormed(_ captions: [Caption], _ rate: FrameRate, file: StaticString = #filePath, line: UInt = #line) {
        for (i, c) in captions.enumerated() {
            XCTAssertEqual(rate.snap(c.range.start), c.range.start, "start on a frame", file: file, line: line)
            XCTAssertEqual(rate.snap(c.range.end), c.range.end, "end on a frame", file: file, line: line)
            XCTAssertGreaterThanOrEqual(c.range.duration, rate.frame, file: file, line: line)
            XCTAssertGreaterThanOrEqual(c.range.start, .zero, file: file, line: line)
            if i > 0 { XCTAssertGreaterThanOrEqual(c.range.start, captions[i - 1].range.end, file: file, line: line) }
        }
    }

    func testNothingSaidNoCaptions() {
        XCTAssertTrue(Project.captionLines([], frameRate: .fps30).isEmpty)
        let blanks = [TranscribedWord(text: "  ", start: s(1), duration: s(0.2)),
                      TranscribedWord(text: "", start: s(2), duration: s(0.2))]
        XCTAssertTrue(Project.captionLines(blanks, frameRate: .fps30).isEmpty)
    }

    func testShortSentenceIsOneCaption() {
        let c = Project.captionLines(words("Hello there world"), frameRate: .fps30)
        XCTAssertEqual(c.count, 1)
        XCTAssertEqual(c[0].text, "Hello there world")
        XCTAssertEqual(c[0].range.start, .zero)
        XCTAssertEqual(c[0].range.end, s(1.1))
    }

    func testSplitsOnPausesAndSentences() {
        let first = words("We went home.")
        let second = words("Then it rained", from: 1.2)       // straight after, but a new sentence
        let third = words("all night", from: 3.0)              // after a pause of more than 0.6 s
        let c = Project.captionLines(first + second + third, frameRate: .fps30)
        XCTAssertEqual(c.map(\.text), ["We went home.", "Then it rained", "all night"])
        assertWellFormed(c, .fps30)
    }

    func testLongSpeechFitsTheLines() {
        let text = (1...60).map { "word\($0)" }.joined(separator: " ")
        let style = CaptionStyle()
        let c = Project.captionLines(words(text, length: 0.2, gap: 0.05), style: style, frameRate: .fps25)
        XCTAssertGreaterThan(c.count, 3)
        for caption in c {
            let lines = caption.text.split(separator: "\n")
            XCTAssertLessThanOrEqual(lines.count, style.maxLines)
            for l in lines { XCTAssertLessThanOrEqual(l.count, style.maxCharactersPerLine) }
            XCTAssertLessThanOrEqual(caption.range.duration, style.maxDuration)
        }
        // Every word is kept, in order.
        let back = c.flatMap { $0.text.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init) }
        XCTAssertEqual(back, text.split(separator: " ").map(String.init))
        assertWellFormed(c, .fps25)
    }

    func testTwoLinesAreBalanced() {
        let c = Project.captionLines(words("one two three four five six seven eight nine"), frameRate: .fps30)
        XCTAssertEqual(c.count, 1)
        let lines = c[0].text.split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertLessThanOrEqual(abs(lines[0].count - lines[1].count), 8)
    }

    func testWordLongerThanALineIsCutNotLost() {
        let long = String(repeating: "x", count: 80)
        let c = Project.captionLines([TranscribedWord(text: long, start: s(1), duration: s(1))], frameRate: .fps30)
        XCTAssertEqual(c.count, 1)
        XCTAssertEqual(c[0].text.replacingOccurrences(of: "\n", with: ""), long)
        XCTAssertTrue(c[0].text.split(separator: "\n").allSatisfy { $0.count <= 32 })
    }

    func testOverlappingAndUnsortedInput() {
        let input = [
            TranscribedWord(text: "second", start: s(0.5), duration: s(0.5)),
            TranscribedWord(text: "first", start: s(0.2), duration: s(1.0)),     // runs over "second"
            TranscribedWord(text: "early", start: s(-0.5), duration: s(0.6)),    // before zero
            TranscribedWord(text: "same", start: s(0.5), duration: s(0.1)),
        ]
        let c = Project.captionLines(input, frameRate: .fps30)
        XCTAssertFalse(c.isEmpty)
        XCTAssertEqual(c.map(\.text).joined(separator: " ").split(separator: " ").count, 4)
        assertWellFormed(c, .fps30)
    }

    func testShortCaptionsLastLongEnoughButNeverOverlap() {
        let input = [TranscribedWord(text: "Hi.", start: s(1), duration: s(0.1)),
                     TranscribedWord(text: "Yes.", start: s(1.3), duration: s(0.1)),
                     TranscribedWord(text: "Go.", start: s(5), duration: s(0.1))]
        let c = Project.captionLines(input, frameRate: .fps30)
        XCTAssertEqual(c.map(\.text), ["Hi.", "Yes.", "Go."])
        XCTAssertEqual(c[0].range.end, c[1].range.start)                // cut short by the next one
        XCTAssertEqual(c[2].range.duration, s(0.8))                       // held for the shortest time
        assertWellFormed(c, .fps30)
    }

    func testManyWordsInOneFrameStillGetAFrameEach() {
        let input = (0..<5).map { TranscribedWord(text: "a\($0).", start: s(1 + Double($0) * 0.001), duration: s(0.001)) }
        let c = Project.captionLines(input, frameRate: .fps30)
        XCTAssertEqual(c.count, 5)
        assertWellFormed(c, .fps30)
    }

    func testNTSC() {
        let rate = FrameRate.ntsc30
        let text = (1...40).map { "w\($0)" }.joined(separator: " ")
        let c = Project.captionLines(words(text, from: 0.017, length: 0.31, gap: 0.37), frameRate: rate)
        XCTAssertFalse(c.isEmpty)
        assertWellFormed(c, rate)
    }

    func testAddCaptionsMakesATrackOnTop() throws {
        var (p, video, _, _, v1, _) = makeProject()
        try p.append(media: video, toTrack: v1)
        let c = Project.captionLines(words("Hello there.") + words("How are you", from: 2), frameRate: .fps30)
        let style = CaptionStyle()
        let id = try p.addCaptions(c, style: style)
        let videos = p.videoTracks
        XCTAssertEqual(videos.last?.id, id)
        XCTAssertEqual(videos.last?.name, "Captions")
        let clips = try XCTUnwrap(p.track(id)).clips
        XCTAssertEqual(clips.count, 2)
        XCTAssertEqual(clips.map(\.range), c.map(\.range))
        XCTAssertEqual(clips.map { $0.title?.text }, c.map(\.text))
        XCTAssertTrue(clips.allSatisfy { $0.transform.y == style.verticalPosition })
        XCTAssertTrue(clips.allSatisfy { p.mediaItem($0.mediaID)?.kind == .title })
        XCTAssertEqual(clips[0].title?.background, style.title.background)
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(p)), p)
    }

    func testAddCaptionsKeepsThemApartAndOnFrames() throws {
        var p = Project(name: "NTSC", settings: ProjectSettings(frameRate: .ntsc30))
        let given: [Caption] = [(text: "one", range: TimeRange(start: s(0.01), end: s(2.01))),
                                (text: "two", range: TimeRange(start: s(1.5), end: s(3))),    // overlaps "one"
                                (text: "  ", range: TimeRange(start: s(4), end: s(5))),        // nothing to show
                                (text: "tiny", range: TimeRange(start: s(6), duration: s(0.001)))]
        let id = try p.addCaptions(given)
        let clips = try XCTUnwrap(p.track(id)).clips
        XCTAssertEqual(clips.map { $0.title?.text }, ["one", "two"])
        XCTAssertEqual(clips[0].end, clips[1].start)
        XCTAssertEqual(p.problems(), [])
    }

    func testAddNoCaptionsChangesNothing() {
        var p = Project(name: "Empty")
        let before = p
        XCTAssertThrowsError(try p.addCaptions([])) { XCTAssertEqual($0 as? CaptionError, .nothingToCaption) }
        XCTAssertEqual(p, before)
    }

    func testTitleAppendMatchesOverwriteForTouchingAndOverlappingFrames() throws {
        for rate in [FrameRate.fps25, .ntsc24, .ntsc30, .ntsc60] {
            var actual = Project(name: "Timeline", settings: ProjectSettings(frameRate: rate))
            let track = try XCTUnwrap(actual.videoTracks.first?.id)
            let index = try actual.trackIndex(track)
            for frame in [-1, 2, 4, 9, 10, 11, 12, 12, 16, 20, 19, 40] {
                var reference = actual
                let start = rate.time(ofFrame: Int64(frame)) - Time(flicks: 1)
                let length = rate.time(ofFrame: 2) + Time(flicks: 1)
                let clip = try actual.insertTitle(TitleContent(text: "At \(frame)"), inTrack: track, at: start,
                                                  duration: length, mode: .overwrite)
                // Feed the same IDs to the full carve, place and sort path.
                reference.media = actual.media
                var incoming = clip
                incoming.start = start
                let result = try reference.placeTogether([(incoming, index)], mode: .overwrite)
                XCTAssertEqual([clip], result)
                XCTAssertEqual(actual, reference)
            }
            XCTAssertEqual(actual.problems(), [])
        }
    }

    func testLongTimedCaptionTrackKeepsSortedWordsAndEveryFrame() throws {
        let rate = FrameRate.ntsc30
        let count = 2_500
        var project = Project(name: "Interview", settings: ProjectSettings(frameRate: rate))
        var lines: [TimedCaption] = []
        for i in 0..<count {
            let start = rate.time(ofFrame: Int64(i * 42))
            let length = rate.time(ofFrame: 42)
            let text = "Line\(i)"
            let word = TranscribedWord(text: text, start: start, duration: length, speaker: i % 3)
            lines.append(TimedCaption(text: text, range: TimeRange(start: start, duration: length), words: [word]))
        }
        let id = try project.addCaptions(timed: lines.reversed())
        let track = try XCTUnwrap(project.track(id))
        XCTAssertEqual(track.clips.map(\.range), lines.map(\.range))
        XCTAssertEqual(track.clips.map { $0.title?.text }, lines.map { Optional($0.text) })
        XCTAssertEqual(track.clips.map { $0.title?.words.first?.speaker }, lines.map { $0.words.first?.speaker })
        XCTAssertEqual(project.media.count, count)
        XCTAssertEqual(project.problems(), [])
    }

    func testChunksCoverEverythingOnce() {
        let chunks = Project.transcriptionChunks(duration: s(130), maxLength: s(55), overlap: s(2))
        XCTAssertEqual(chunks.count, 3)
        XCTAssertEqual(chunks.first?.range.start, .zero)
        XCTAssertEqual(chunks.last?.range.end, s(130))
        for c in chunks { XCTAssertLessThanOrEqual(c.range.duration, s(55)) }
        for (a, b) in zip(chunks, chunks.dropFirst()) {
            XCTAssertEqual(a.owned.end, b.owned.start)
            XCTAssertEqual(a.range.end - b.range.start, s(2))
            XCTAssertEqual(a.owned.end, b.range.start + s(1))   // the middle of the overlap
        }
        XCTAssertTrue(Project.transcriptionChunks(duration: .zero, maxLength: s(55), overlap: s(2)).isEmpty)
        XCTAssertEqual(Project.transcriptionChunks(duration: s(10), maxLength: s(55), overlap: s(2)).count, 1)
        XCTAssertEqual(Project.transcriptionChunks(duration: s(55), maxLength: s(55), overlap: s(2)).count, 1)
    }

    func testMergeKeepsAWordHeardTwiceOnce() {
        let chunks = Project.transcriptionChunks(duration: s(100), maxLength: s(55), overlap: s(2))
        XCTAssertEqual(chunks.count, 2)
        // "edge" is said at 53.5 s on the timeline: in both pieces (the second starts at 53 s).
        let a = [TranscribedWord(text: "start", start: s(1), duration: s(0.4)),
                 TranscribedWord(text: "edge", start: s(53.5), duration: s(0.4))]
        let b = [TranscribedWord(text: "edge", start: s(0.5), duration: s(0.4)),
                 TranscribedWord(text: "late", start: s(10), duration: s(0.4))]
        let merged = Project.mergeTranscriptions([(chunk: chunks[0], words: a), (chunk: chunks[1], words: b)])
        XCTAssertEqual(merged.map(\.text), ["start", "edge", "late"])
        XCTAssertEqual(merged.last?.start, s(63))
    }
}
