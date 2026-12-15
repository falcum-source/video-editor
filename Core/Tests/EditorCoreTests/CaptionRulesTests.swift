import XCTest
@testable import EditorCore

final class CaptionRulesTests: XCTestCase {
    /// Words said one after another, each `length` seconds with `gap` seconds between.
    func words(_ text: String, from start: Double = 0, length: Double = 0.3, gap: Double = 0.1,
               speaker: Int? = nil) -> [TranscribedWord] {
        var at = start
        return text.split(separator: " ").map { word in
            defer { at += length + gap }
            return TranscribedWord(text: String(word), start: s(at), duration: s(length), confidence: 0.9, speaker: speaker)
        }
    }

    func texts(_ c: [TimedCaption]) -> [String] { c.map { $0.text.replacingOccurrences(of: "\n", with: " ") } }

    func assertWellFormed(_ captions: [TimedCaption], _ rate: FrameRate, file: StaticString = #filePath, line: UInt = #line) {
        for (i, c) in captions.enumerated() {
            XCTAssertEqual(rate.snap(c.range.start), c.range.start, file: file, line: line)
            XCTAssertEqual(rate.snap(c.range.end), c.range.end, file: file, line: line)
            XCTAssertGreaterThanOrEqual(c.range.duration, rate.frame, file: file, line: line)
            if i > 0 { XCTAssertGreaterThanOrEqual(c.range.start, captions[i - 1].range.end, file: file, line: line) }
        }
    }

    // MARK: Modes

    func testOneWordAtATime() {
        let style = CaptionStyle().withMode(.singleWord)
        let c = Project.timedCaptionLines(words("this is one word at a time"), style: style, frameRate: .fps30)
        XCTAssertEqual(texts(c), ["this", "is", "one", "word", "at", "a", "time"])
        // Each stays until the next (gaps of 0.1 s are closed).
        for (a, b) in zip(c, c.dropFirst()) { XCTAssertEqual(a.range.end, b.range.start) }
        assertWellFormed(c, .fps30)
    }

    func testShortPhrasesAreAFewWordsOnOneLine() {
        let style = CaptionStyle().withMode(.shortPhrases)
        let text = "so today we are going to play some ranked games and try to climb"
        let c = Project.timedCaptionLines(words(text, length: 0.2, gap: 0.05), style: style, frameRate: .fps30)
        XCTAssertGreaterThan(c.count, 3)
        for caption in c {
            XCTAssertFalse(caption.text.contains("\n"))
            XCTAssertLessThanOrEqual(caption.words.count, 3)
        }
        XCTAssertEqual(texts(c).joined(separator: " "), text)
        assertWellFormed(c, .fps30)
    }

    func testMaxWordsPerCaption() {
        var style = CaptionStyle()
        style.maxWordsPerCaption = 2
        let c = Project.timedCaptionLines(words("one two three four five"), style: style, frameRate: .fps30)
        XCTAssertTrue(c.allSatisfy { $0.words.count <= 2 })
        XCTAssertEqual(texts(c).joined(separator: " "), "one two three four five")
    }

    func testAtMostTwoLines() {
        var style = CaptionStyle()
        style.maxLines = 5
        style.maxCharactersPerLine = 10
        let text = (1...30).map { "w\($0)" }.joined(separator: " ")
        let c = Project.timedCaptionLines(words(text, length: 0.1, gap: 0.02), style: style, frameRate: .fps30)
        XCTAssertTrue(c.allSatisfy { $0.text.split(separator: "\n").count <= 2 })
    }

    // MARK: Where captions break

    func testNumbersStayTogether() {
        let style = CaptionStyle().withMode(.shortPhrases)
        let c = Project.timedCaptionLines(words("and I got 20 kills that round"), style: style, frameRate: .fps30)
        XCTAssertTrue(texts(c).contains { $0.contains("20 kills") }, "\(texts(c))")
    }

    func testNamesStayTogether() {
        let style = CaptionStyle().withMode(.shortPhrases)
        let c = Project.timedCaptionLines(words("then we flew to New York yesterday"), style: style, frameRate: .fps30)
        XCTAssertTrue(texts(c).contains { $0.contains("New York") }, "\(texts(c))")
        XCTAssertFalse(texts(c).contains { $0.hasSuffix(" to") }, "\(texts(c))")
    }

    func testWithoutKeepTogetherItFillsTheCaption() {
        var style = CaptionStyle().withMode(.shortPhrases)
        style.keepNamesAndNumbersTogether = false
        let c = Project.timedCaptionLines(words("then we flew to New York yesterday"), style: style, frameRate: .fps30)
        XCTAssertEqual(texts(c).first, "then we flew")
        XCTAssertEqual(c.first?.words.count, 3)
    }

    func testLineBreakAvoidsSplittingAName() {
        // "Counter Strike" would be split by a plain balance.
        let lines = Project.balanced(["we", "played", "some", "Counter", "Strike", "today"], perLine: 22, keepTogether: true)
        XCTAssertEqual(lines.count, 2)
        XCTAssertFalse(lines[0].hasSuffix("Counter"), "\(lines)")
    }

    func testPrefersACommaOverAFullCaption() {
        var style = CaptionStyle()
        style.maxCharactersPerLine = 20
        style.maxLines = 1
        let c = Project.timedCaptionLines(words("we pushed the site, and they rotated back"), style: style,
                                          frameRate: .fps30)
        XCTAssertEqual(texts(c).first, "we pushed the site,")
    }

    func testBreaksAtTheLongestPause() {
        var style = CaptionStyle()
        style.maxCharactersPerLine = 24
        style.maxLines = 1
        // A 0.45 s pause (not long enough to split by itself) after "go".
        let w = words("ready set go", length: 0.2, gap: 0.05) + words("fight them all now", from: 1.2, length: 0.2, gap: 0.05)
        let c = Project.timedCaptionLines(w, style: style, frameRate: .fps30)
        XCTAssertEqual(texts(c).first, "ready set go")
    }

    func testSpeakerChangeStartsACaption() {
        let w = words("are you ready", speaker: 0) + words("yes let's go", from: 1.2, speaker: 1)
        let c = Project.timedCaptionLines(w, frameRate: .fps30)
        XCTAssertEqual(texts(c), ["are you ready", "yes let's go"])
        XCTAssertEqual(Project.mainSpeaker(c[1].words), 1)
    }

    // MARK: Timing

    func testShortGapsAreClosedLongOnesKept() {
        var style = CaptionStyle()
        style.minDuration = .zero
        let w = words("First.", from: 0) + words("Second.", from: 0.5) + words("Third.", from: 3)
        let c = Project.timedCaptionLines(w, style: style, frameRate: .fps30)
        XCTAssertEqual(c.count, 3)
        XCTAssertEqual(c[0].range.end, c[1].range.start)           // 0.2 s gap closed
        XCTAssertEqual(c[1].range.end, s(0.8))                     // 2.2 s gap kept
        style.closeGapsUnder = .zero
        let open = Project.timedCaptionLines(w, style: style, frameRate: .fps30)
        XCTAssertEqual(open[0].range.end, s(0.3))
    }

    func testMinAndMaxDuration() {
        var style = CaptionStyle()
        style.minDuration = s(1.5)
        style.maxDuration = s(2)
        let c = Project.timedCaptionLines(words("Hi.") + words((1...30).map { "w\($0)" }.joined(separator: " "),
                                                               from: 5, length: 0.2, gap: 0.05),
                                          style: style, frameRate: .fps30)
        XCTAssertEqual(c[0].range.duration, s(1.5))
        XCTAssertTrue(c.allSatisfy { $0.range.duration <= s(2) })
        assertWellFormed(c, .fps30)
    }

    // MARK: Clean-up

    func testFillersLeftOutOfCaptionsOnly() {
        var style = CaptionStyle()
        style.cleanup.removeFillers = true
        let w = words("Um, the game was, uh. great and um yeah")
        let c = Project.timedCaptionLines(w, style: style, frameRate: .fps30)
        XCTAssertEqual(texts(c), ["The game was.", "great and yeah"])
        // The words kept their own timing.
        XCTAssertEqual(c[0].words.first?.start, w[1].start)
    }

    func testOwnFillerList() {
        let cleanup = CaptionCleanup(removeFillers: true, fillers: ["like", "you know"])
        let out = Project.cleanedCaptionWords(words("it was like so good you know"), cleanup: cleanup)
        XCTAssertEqual(out.map(\.text), ["it", "was", "so", "good"])
        let dutch = CaptionCleanup(language: "nl-BE", removeFillers: true)
        XCTAssertEqual(Project.cleanedCaptionWords(words("ehm dat was euh goed"), cleanup: dutch).map(\.text),
                       ["dat", "was", "goed"])
    }

    func testProfanityMasked() {
        var cleanup = CaptionCleanup(profanity: .mask)
        let w = words("what the Fuck! that's bullshit, man")
        XCTAssertEqual(Project.cleanedCaptionWords(w, cleanup: cleanup).map(\.text),
                       ["what", "the", "F***!", "that's", "b*******,", "man"])
        cleanup.profanity = .hide
        XCTAssertEqual(Project.cleanedCaptionWords(w, cleanup: cleanup)[2].text, "****!")
        cleanup.allowedWords = ["bullshit"]
        XCTAssertEqual(Project.cleanedCaptionWords(w, cleanup: cleanup)[4].text, "bullshit,")
        cleanup.extraProfanity = ["man*"]
        XCTAssertEqual(Project.cleanedCaptionWords(w, cleanup: cleanup)[5].text, "***")
        XCTAssertTrue(CaptionCleanup().isProfane("motherfucker"))
        XCTAssertTrue(CaptionCleanup().isProfane("Kut!"))
        XCTAssertFalse(CaptionCleanup().isProfane("class"))
        XCTAssertFalse(CaptionCleanup().isProfane("assistant"))
        XCTAssertFalse(CaptionCleanup().isProfane("Dickens"))
    }

    func testProfanityRangesForBleeps() {
        let w = words("oh shit we lost")
        let ranges = Project.profanityRanges(w, cleanup: CaptionCleanup())
        XCTAssertEqual(ranges, [TimeRange(start: w[1].start, duration: w[1].duration)])
    }

    func testCleanupOffChangesNothing() {
        let w = words("um fuck uh")
        XCTAssertEqual(Project.cleanedCaptionWords(w, cleanup: CaptionCleanup()), w)
    }

    // MARK: Speakers

    func speakerStyle() -> CaptionStyle {
        var style = CaptionStyle()
        style.speakerStyles = [CaptionSpeakerStyle(speaker: 1, color: RGBA(1, 0, 0), verticalPosition: 0.3,
                                                   horizontalPosition: -0.2)]
        return style
    }

    func testSpeakersGetTheirLookAndPlace() throws {
        var p = Project(name: "Talk")
        let w = words("are you ready", speaker: 0) + words("yes let's go", from: 1.2, speaker: 1)
        let style = speakerStyle()
        let id = try p.addCaptions(timed: Project.timedCaptionLines(w, style: style, frameRate: .fps30), style: style)
        let clips = try XCTUnwrap(p.track(id)).clips
        XCTAssertEqual(clips.count, 2)
        XCTAssertEqual(clips[0].title?.color, .white)
        XCTAssertEqual(clips[0].transform.y, 0.38)
        XCTAssertEqual(clips[1].title?.color, RGBA(1, 0, 0))
        XCTAssertEqual(clips[1].transform.y, 0.3)
        XCTAssertEqual(clips[1].transform.x, -0.2)
        XCTAssertEqual(clips[1].title?.words.map(\.speaker), [1, 1, 1])
        // A new look keeps each speaker's colour.
        try p.restyleCaptions(trackID: id, style: speakerStyle().withLook(of: try XCTUnwrap(CaptionStyle.preset(id: "pop")).style))
        let restyled = try XCTUnwrap(p.track(id)).clips
        XCTAssertEqual(restyled[1].title?.color, RGBA(1, 0, 0))
        XCTAssertEqual(restyled[1].title?.fontName, "AvenirNext-Heavy")
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(p)), p)
    }

    func testAssigningASpeaker() throws {
        var p = Project(name: "Talk")
        let id = try p.addCaptions(timed: Project.timedCaptionLines(words("hello there"), frameRate: .fps30))
        let clip = try XCTUnwrap(p.track(id)?.clips.first)
        try p.setCaptionSpeaker(clip.id, speaker: 1, style: speakerStyle())
        let after = try XCTUnwrap(p.clip(clip.id))
        XCTAssertEqual(after.title?.words.map(\.speaker), [1, 1])
        XCTAssertEqual(after.title?.color, RGBA(1, 0, 0))
        XCTAssertEqual(after.transform.x, -0.2)
        // A typed caption (no word timing) gets words spread over it.
        let typed = try p.insertTitle(TitleContent(text: "typed in here"), inTrack: id, at: s(5), duration: s(3))
        try p.setCaptionSpeaker(typed.id, speaker: 0)
        let words = try XCTUnwrap(p.clip(typed.id)?.title?.words)
        XCTAssertEqual(words.map(\.text), ["typed", "in", "here"])
        XCTAssertEqual(words.map(\.speaker), [0, 0, 0])
        XCTAssertEqual(p.problems(), [])
    }

    func testSpeakerPalette() {
        let style = CaptionStyle().withSpeakerColors(count: 3)
        XCTAssertEqual(style.speakerStyles.map(\.speaker), [0, 1, 2])
        XCTAssertEqual(style.look(for: 1).title.color, CaptionSpeakerStyle.palette[1])
        XCTAssertEqual(style.look(for: nil).title.color, style.title.color)
    }

    func testCaptionsFromATranscriptKeepSpeakers() {
        let tw = [TimelineWord(text: "hi", range: TimeRange(start: s(1), duration: s(0.3)), clipID: UUID(),
                               trackID: UUID(), mediaID: UUID(), index: 0, confidence: 0.8, speaker: 2)]
        let w = Project.captionWords(tw)
        XCTAssertEqual(w, [TranscribedWord(text: "hi", start: s(1), duration: s(0.3), confidence: 0.8, speaker: 2)])
    }

    // MARK: Cutting again

    func testResegmentKeepsTypedFixesAndTiming() throws {
        var p = Project(name: "Fix")
        let w = words("we played sum ranked games today and it went well")
        let id = try p.addCaptions(timed: Project.timedCaptionLines(w, frameRate: .fps30))
        var clip = try XCTUnwrap(p.track(id)?.clips.first)
        var title = try XCTUnwrap(clip.title)
        title.text = title.text.replacingOccurrences(of: "sum", with: "some")     // same number of words
        title.color = RGBA(0, 1, 0)                                                // a look set on this one
        try p.setTitle(clip.id, title)
        clip.title = title
        try p.resegmentCaptions(trackID: id, style: CaptionStyle().withMode(.singleWord))
        let clips = try XCTUnwrap(p.track(id)).clips
        XCTAssertEqual(clips.compactMap { $0.title?.text },
                       ["we", "played", "some", "ranked", "games", "today", "and", "it", "went", "well"])
        XCTAssertEqual(clips[2].start, FrameRate.fps30.snap(w[2].start))
        XCTAssertEqual(clips[2].title?.color, RGBA(0, 1, 0))
        XCTAssertEqual(clips[2].title?.words.first?.start, .zero)
        XCTAssertEqual(p.tracks.filter(\.isCaptions).count, 1)
        XCTAssertEqual(p.problems(), [])
        // Not keeping the looks: the style's.
        try p.resegmentCaptions(trackID: id, style: CaptionStyle(), keepLooks: false)
        let again = try XCTUnwrap(p.track(id)).clips
        XCTAssertEqual(again.count, 1)
        XCTAssertEqual(again[0].title?.text.replacingOccurrences(of: "\n", with: " "),
                       "we played some ranked games today and it went well")
        XCTAssertEqual(again[0].title?.color, .white)
    }

    func testResegmentSpreadsAnEditedCaption() throws {
        var p = Project(name: "Edit")
        let id = try p.addCaptions(timed: Project.timedCaptionLines(words("hello world"), frameRate: .fps30))
        let clip = try XCTUnwrap(p.track(id)?.clips.first)
        var title = try XCTUnwrap(clip.title)
        title.text = "hello big wide world"
        try p.setTitle(clip.id, title)
        try p.resegmentCaptions(trackID: id, style: CaptionStyle().withMode(.singleWord))
        let clips = try XCTUnwrap(p.track(id)).clips
        XCTAssertEqual(clips.compactMap { $0.title?.text }, ["hello", "big", "wide", "world"])
        XCTAssertEqual(clips.first?.start, clip.start)
        XCTAssertLessThanOrEqual(try XCTUnwrap(clips.last?.end), clip.end + s(1))
        XCTAssertEqual(p.problems(), [])
    }

    func testResegmentLockedOrEmpty() throws {
        var p = Project(name: "Locked")
        let id = try p.addCaptions(timed: Project.timedCaptionLines(words("hello world"), frameRate: .fps30))
        let t = try p.trackIndex(id)
        p.tracks[t].locked = true
        let before = p
        XCTAssertThrowsError(try p.resegmentCaptions(trackID: id, style: CaptionStyle()))
        XCTAssertEqual(p, before)
        XCTAssertThrowsError(try p.resegmentCaptions(trackID: p.tracks[0].id, style: CaptionStyle())) {
            XCTAssertEqual($0 as? CaptionError, .noCaptionsOnTrack)
        }
    }

    // MARK: Translation

    func testWordsByLength() {
        let range = TimeRange(start: s(2), duration: s(3))
        let w = Project.wordsByLength("a wonderful day", over: range, speaker: 3)
        XCTAssertEqual(w.map(\.text), ["a", "wonderful", "day"])
        XCTAssertEqual(w.first?.start, range.start)
        XCTAssertEqual(w.last?.end, range.end)
        for (a, b) in zip(w, w.dropFirst()) { XCTAssertEqual(a.end, b.start) }
        XCTAssertGreaterThan(w[1].duration, w[2].duration)
        XCTAssertTrue(w.allSatisfy { $0.speaker == 3 })
        XCTAssertTrue(Project.wordsByLength("  ", over: range).isEmpty)
        XCTAssertTrue(Project.wordsByLength("x", over: TimeRange(start: s(1), duration: .zero)).isEmpty)
    }

    func testTranslatedTrack() throws {
        var p = Project(name: "Translate")
        let w = words("Hello there.", speaker: 1) + words("How are you", from: 2)
        let style = speakerStyle()
        let id = try p.addCaptions(timed: Project.timedCaptionLines(w, style: style, frameRate: .fps30), style: style)
        let source = try XCTUnwrap(p.track(id)).clips
        let long = (1...20).map { "mot\($0)" }.joined(separator: " ")
        let fr = try p.addTranslatedCaptions(from: id, translations: [source[0].id: "Bonjour à vous.", source[1].id: long],
                                             language: "fr", style: style)
        let track = try XCTUnwrap(p.track(fr))
        XCTAssertEqual(track.name, "Captions (fr)")
        XCTAssertTrue(track.isCaptions)
        XCTAssertEqual(track.clips.map(\.range), source.map(\.range))
        XCTAssertEqual(track.clips[0].title?.text, "Bonjour à vous.")
        XCTAssertEqual(track.clips[0].title?.color, source[0].title?.color)
        XCTAssertEqual(track.clips[0].transform, source[0].transform)
        XCTAssertEqual(track.clips[0].title?.words.map(\.speaker), [1, 1, 1])
        XCTAssertEqual(track.clips[0].title?.words.first?.start, .zero)
        let lines = try XCTUnwrap(track.clips[1].title?.text).split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines.joined(separator: " "), long)
        XCTAssertEqual(p.problems(), [])
        // Only some translated: the others are left out; none: refused.
        let partial = try p.addTranslatedCaptions(from: id, translations: [source[1].id: "Wie geht's"], language: "de")
        XCTAssertEqual(p.track(partial)?.clips.count, 1)
        let before = p
        XCTAssertThrowsError(try p.addTranslatedCaptions(from: id, translations: [:], language: "es"))
        XCTAssertEqual(p, before)
    }

    // MARK: Bleeps and subtitles

    func testBleepRangesFromMaskedCaptions() throws {
        var p = Project(name: "Bleep")
        var style = CaptionStyle()
        style.cleanup.profanity = .mask
        let w = words("oh shit fuck that")
        let id = try p.addCaptions(timed: Project.timedCaptionLines(w, style: style, frameRate: .fps30), style: style)
        XCTAssertEqual(p.track(id)?.clips.first?.title?.text, "oh s*** f*** that")
        let ranges = try p.bleepRanges(trackID: id)
        XCTAssertEqual(ranges.count, 2)
        XCTAssertEqual(ranges[0].start, FrameRate.fps30.floor(w[1].start))
        XCTAssertTrue(Project.isMasked("f***!"))
        XCTAssertTrue(Project.isMasked("****"))
        XCTAssertFalse(Project.isMasked("a*b"))
        XCTAssertFalse(Project.isMasked("*"))
    }

    func testSubtitlesMatchTheBurnedInCaptions() throws {
        var p = Project(name: "Same")
        var style = CaptionStyle().withMode(.shortPhrases)
        style.cleanup = CaptionCleanup(removeFillers: true, profanity: .mask)
        let w = words("um so today I got 20 kills in New York and it was shit") + words("Then we left.", from: 9)
        let id = try p.addCaptions(timed: Project.timedCaptionLines(w, style: style, frameRate: .fps30), style: style)
        let fromTrack = p.subtitleCues(trackID: id, keepStyling: false,
                                       window: TimeRange(start: .zero, duration: s(100)))
        let fromWords = Project.subtitleCues(words: w, style: style, frameRate: .fps30)
        XCTAssertEqual(fromTrack.map(\.text), fromWords.map(\.text))
        XCTAssertEqual(fromTrack.map(\.range), fromWords.map(\.range))
        XCTAssertEqual(SubtitleWriter.srt(fromTrack), SubtitleWriter.srt(fromWords))
    }

    func testWebVTTVoices() throws {
        var p = Project(name: "Voices")
        let w = words("are you ready", speaker: 0) + words("yes", from: 1.5, speaker: 1)
        _ = try p.addCaptions(timed: Project.timedCaptionLines(w, frameRate: .fps30))
        let vtt = p.subtitleText(format: .webVTT, options: SubtitleOptions(speakerNames: [0: "Ana", 1: "<Bo>"]))
        XCTAssertTrue(vtt.contains("<v Ana>are you ready"), vtt)
        XCTAssertTrue(vtt.contains("<v &lt;Bo&gt;>yes"), vtt)
        XCTAssertFalse(p.subtitleText(format: .webVTT).contains("<v "))
    }

    // MARK: Saved files

    func testOlderSavedStylesAndWordsOpen() throws {
        let old = #"{"maxCharactersPerLine":20,"maxLines":1,"minDuration":1,"maxDuration":2,"gapToSplit":3,"#
            + #""title":{"text":"","fontName":"A","size":0.05,"color":{"red":1,"green":1,"blue":1,"alpha":1},"#
            + #""alignment":"center","background":{"red":0,"green":0,"blue":0,"alpha":0}},"verticalPosition":0.4}"#
        let style = try JSONDecoder().decode(CaptionStyle.self, from: Data(old.utf8))
        XCTAssertEqual(style.mode, .lines)
        XCTAssertEqual(style.maxCharactersPerLine, 20)
        XCTAssertEqual(style.gapToSplit, Time(flicks: 3))
        XCTAssertEqual(style.cleanup, CaptionCleanup())
        XCTAssertEqual(style.closeGapsUnder, CaptionStyle().closeGapsUnder)
        // A style round-trips and an empty one opens with the defaults.
        var full = CaptionStyle().withMode(.shortPhrases).withSpeakerColors(count: 2)
        full.cleanup = CaptionCleanup(language: "nl", removeFillers: true, fillers: ["zeg maar"], profanity: .hide,
                                      extraProfanity: ["x*"], allowedWords: ["kut"])
        XCTAssertEqual(try JSONDecoder().decode(CaptionStyle.self, from: JSONEncoder().encode(full)), full)
        XCTAssertEqual(try JSONDecoder().decode(CaptionStyle.self, from: Data("{}".utf8)), CaptionStyle())
        let word = try JSONDecoder().decode(TitleWord.self, from: JSONEncoder().encode(
            TitleWord(text: "a", start: s(1), duration: s(1))))
        XCTAssertNil(word.speaker)
        let spoken = TitleWord(text: "a", start: s(1), duration: s(1), speaker: 2)
        XCTAssertEqual(try JSONDecoder().decode(TitleWord.self, from: JSONEncoder().encode(spoken)), spoken)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(TitleWord(text: "a", start: .zero, duration: .zero)),
                              as: UTF8.self).contains("speaker"))
        let heard = TranscribedWord(text: "b", start: s(1), duration: s(1), confidence: 0.5, speaker: 1)
        XCTAssertEqual(try JSONDecoder().decode(TranscribedWord.self, from: JSONEncoder().encode(heard)), heard)
    }
}

/// Caption edits for the random-edit test (EditTests.swift, cases 76–79). Failures that are only "nothing to do"
/// are swallowed: the edits are all-or-nothing, so the project is unchanged then.
enum CaptionEdits {
    static func random<R: RandomNumberGenerator>(_ p: inout Project, kind: Int, clip: Clip?, time: Time,
                                                 dice: inout R) throws {
        let modes = CaptionMode.allCases
        func style() -> CaptionStyle {
            var s = CaptionStyle().withMode(modes.randomElement(using: &dice)!)
            s.maxCharactersPerLine = Int.random(in: 0...40, using: &dice)
            s.closeGapsUnder = Time(seconds: Double.random(in: 0...1, using: &dice))
            s.cleanup = CaptionCleanup(removeFillers: Bool.random(using: &dice),
                                       profanity: ProfanityFilter.allCases.randomElement(using: &dice)!)
            return s.withSpeakerColors(count: Int.random(in: 0...3, using: &dice))
        }
        let captionTrack = p.tracks.filter { $0.kind == .video && $0.clips.contains { $0.title != nil } }
            .randomElement(using: &dice)
        do {
            switch kind {
            case 76:
                let words = (0..<Int.random(in: 0...12, using: &dice)).map { i in
                    TranscribedWord(text: ["um", "New", "York", "20", "kills", "shit,", "go."][i % 7],
                                    start: time + Time(seconds: Double(i) * 0.37),
                                    duration: Time(seconds: Double.random(in: 0...0.5, using: &dice)),
                                    speaker: Int.random(in: -1...2, using: &dice) < 0 ? nil : i % 3)
                }
                let st = style()
                try p.addCaptions(timed: Project.timedCaptionLines(words, style: st, frameRate: p.settings.frameRate), style: st)
            case 77:
                if let track = captionTrack {
                    try p.resegmentCaptions(trackID: track.id, style: style(), keepLooks: Bool.random(using: &dice))
                }
            case 78:
                if let clip, clip.title != nil {
                    try p.setCaptionSpeaker(clip.id, speaker: Bool.random(using: &dice) ? nil : Int.random(in: 0...3, using: &dice),
                                            style: Bool.random(using: &dice) ? style() : nil)
                }
            default:
                if let track = captionTrack {
                    var translations: [UUID: String] = [:]
                    for c in track.clips where Bool.random(using: &dice) { translations[c.id] = "vertaald woord hier" }
                    try p.addTranslatedCaptions(from: track.id, translations: translations, language: "nl", style: style())
                    _ = try p.bleepRanges(trackID: track.id)
                }
            }
        } catch is CaptionError {
            return
        }
    }
}
