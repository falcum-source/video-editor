import XCTest
@testable import EditorCore

final class TitleStyleTests: XCTestCase {
    func title(_ text: String = "one two three four", _ inStyle: TextAnimationStyle = .none,
               out: TextOutStyle = .none, inDuration: Double = 0.4, outDuration: Double = 0.4,
               words: [TitleWord] = []) -> TitleContent {
        TitleContent(text: text, animation: TitleAnimation(inStyle: inStyle, outStyle: out, inDuration: s(inDuration),
                                                           outDuration: s(outDuration)), words: words)
    }

    func title(_ inStyle: TextAnimationStyle, out: TextOutStyle = .none, inDuration: Double = 0.4,
               outDuration: Double = 0.4, words: [TitleWord] = []) -> TitleContent {
        title("one two three four", inStyle, out: out, inDuration: inDuration, outDuration: outDuration, words: words)
    }

    func title(out: TextOutStyle) -> TitleContent { title("one two three four", .none, out: out) }

    // MARK: Saving

    func testOldTitlesStillOpen() throws {
        let json = #"{"text":"Hi","fontName":"Georgia","size":0.1,"color":{"red":1,"green":1,"blue":1,"alpha":1},"alignment":"center","background":{"red":0,"green":0,"blue":0,"alpha":0.5}}"#
        let old = try JSONDecoder().decode(TitleContent.self, from: Data(json.utf8))
        XCTAssertEqual(old, TitleContent(text: "Hi", fontName: "Georgia", size: 0.1, background: RGBA(0, 0, 0, 0.5)))
        XCTAssertEqual(old.animation, .none)
        XCTAssertEqual(old.backgroundStyle, .box)
        XCTAssertNil(old.outline)
        XCTAssertFalse(old.isAnimated)
        XCTAssertTrue(old.layout(at: s(1), clipDuration: s(3)).isAtRest)
        let word = try JSONDecoder().decode(TitleWord.self, from: Data(#"{"text":"a","start":0,"duration":10}"#.utf8))
        XCTAssertFalse(word.emphasis)
    }

    func testStyledTitleSurvivesSaving() throws {
        var (p, _, _, _, v1, _) = makeProject()
        for preset in CaptionStyle.presets {
            var content = preset.style.title
            content.text = "Hello there"
            content.words = [TitleWord(text: "Hello", start: .zero, duration: s(0.5), emphasis: true),
                             TitleWord(text: "there", start: s(0.5), duration: s(0.5))]
            try p.insertTitle(content, inTrack: v1, at: p.duration)
        }
        let back = try ProjectFile.decode(ProjectFile.encode(p))
        XCTAssertEqual(back, p)
        XCTAssertEqual(p.problems(), [])
    }

    func testPresetsAreDistinctAndRoundTrip() throws {
        let presets = CaptionStyle.presets
        XCTAssertGreaterThanOrEqual(presets.count, 8)
        XCTAssertEqual(Set(presets.map(\.id)).count, presets.count)
        XCTAssertEqual(Set(presets.map(\.style)).count, presets.count)
        for name in ["Clean", "Pop", "Karaoke", "Bold outline", "Typewriter", "Boxed", "Neon", "Minimal lower",
                     "Gamer punch"] {
            XCTAssertTrue(presets.contains { $0.name == name }, name)
        }
        for preset in presets {
            let data = try JSONEncoder().encode(preset.style)
            XCTAssertEqual(try JSONDecoder().decode(CaptionStyle.self, from: data), preset.style)
            XCTAssertEqual(preset.style.title.clamped(), preset.style.title, preset.id)
        }
        XCTAssertEqual(CaptionStyle.preset(id: "gamerPunch")?.style.title.animation.inStyle, .punch)
        XCTAssertTrue(CaptionStyle.preset(id: "gamerPunch")?.style.title.uppercase == true)
    }

    func testValuesAreKeptInRange() throws {
        var (p, _, _, _, v1, _) = makeProject()
        var content = TitleContent(outline: RGBA(2, 0, 0), outlineWidth: 9, shadowRadius: .nan, shadowOffsetY: -5)
        content.animation.inDuration = s(-1)
        content.words = [TitleWord(text: "x", start: s(-1), duration: s(-2))]
        let clip = try p.insertTitle(content, inTrack: v1, at: .zero)
        let t = try XCTUnwrap(clip.title)
        XCTAssertEqual(t.outline, RGBA(1, 0, 0))
        XCTAssertEqual(t.outlineWidth, 0.5)
        XCTAssertEqual(t.shadowRadius, 0.15)
        XCTAssertEqual(t.shadowOffsetY, -1)
        XCTAssertEqual(t.animation.inDuration, .zero)
        XCTAssertEqual(t.words, [TitleWord(text: "x", start: .zero, duration: .zero)])
    }

    // MARK: Words

    func testWordRanges() {
        let text = "  Hello,  big\nworld! "
        XCTAssertEqual(TitleContent.wordRanges(in: text).map { String(text[$0]) }, ["Hello,", "big", "world!"])
        XCTAssertTrue(TitleContent.wordRanges(in: " \n ").isEmpty)
        XCTAssertEqual(TitleContent(text: "straße", uppercase: true).displayText, "STRASSE")
    }

    func testEmphasis() {
        XCTAssertTrue(TitleContent.isEmphatic("WHAT"))
        XCTAssertTrue(TitleContent.isEmphatic("no!"))
        XCTAssertTrue(TitleContent.isEmphatic("no!\""))
        XCTAssertFalse(TitleContent.isEmphatic("I"))
        XCTAssertFalse(TitleContent.isEmphatic("Hello"))
        XCTAssertFalse(TitleContent.isEmphatic("123"))
        // Typed emphasis is used when there is no timing; uppercase display doesn't make every word emphatic.
        var t = title("go NOW please!", .none)
        t.uppercase = true
        t.emphasisColor = .white
        let state = t.layout(at: s(1), clipDuration: s(3))
        XCTAssertEqual(state.words.map(\.emphasis), [false, true, true])
        XCTAssertEqual(state.words[1].scale, 1.15)
        // Timing's own marks win.
        t.words = [TitleWord(text: "GO", start: .zero, duration: s(1), emphasis: true),
                   TitleWord(text: "NOW", start: s(1), duration: s(1)),
                   TitleWord(text: "PLEASE!", start: s(2), duration: s(1))]
        XCTAssertEqual(t.layout(at: s(1), clipDuration: s(3)).words.map(\.emphasis), [true, false, false])
    }

    // MARK: Layout of each style

    func testNoAnimationIsAlwaysAtRest() {
        let t = title()
        for time in [0, 0.1, 1, 2.99] {
            let state = t.layout(at: s(time), clipDuration: s(3))
            XCTAssertTrue(state.isAtRest)
            XCTAssertEqual(state.words.count, 4)
        }
    }

    func testFadeInAndOut() {
        let t = title(.fade, out: .fade)
        XCTAssertEqual(t.layout(at: .zero, clipDuration: s(3)).opacity, 0)
        XCTAssertEqual(t.layout(at: s(0.2), clipDuration: s(3)).opacity, 0.5, accuracy: 1e-9)
        XCTAssertTrue(t.layout(at: s(0.4), clipDuration: s(3)).isAtRest)
        XCTAssertTrue(t.layout(at: s(1.5), clipDuration: s(3)).isAtRest)
        XCTAssertEqual(t.layout(at: s(2.8), clipDuration: s(3)).opacity, 0.5, accuracy: 1e-9)
        XCTAssertEqual(t.layout(at: s(3), clipDuration: s(3)).opacity, 0, accuracy: 1e-9)
        // Smooth: slow at the ends.
        let early = t.layout(at: s(0.04), clipDuration: s(3)).opacity
        XCTAssertLessThan(early, 0.1 / 2)
    }

    func testInAndOutShareAShortClip() {
        let t = title(.fade, out: .fade, inDuration: 1, outDuration: 1)
        let lengths = t.outLengths(s(1))
        XCTAssertEqual(lengths.in + lengths.out, s(1))
        XCTAssertEqual(t.layout(at: s(0.5), clipDuration: s(1)).opacity, 1, accuracy: 1e-6)
        XCTAssertTrue(t.layout(at: .zero, clipDuration: .zero).opacity.isFinite)   // nothing breaks at zero length
    }

    func testPopOvershoots() {
        let t = title(.pop)
        XCTAssertEqual(t.layout(at: .zero, clipDuration: s(3)).scale, 0.5, accuracy: 1e-9)
        let scales = stride(from: 0.0, through: 0.4, by: 0.02).map { t.layout(at: s($0), clipDuration: s(3)).scale }
        XCTAssertGreaterThan(scales.max()!, 1.01)
        XCTAssertEqual(scales.last!, 1, accuracy: 1e-9)
        XCTAssertEqual(t.layout(at: s(0.2), clipDuration: s(3)).opacity, 1)
    }

    func testScaleUpSlideUpAndBounce() {
        let up = title(.scaleUp).layout(at: s(0.2), clipDuration: s(3))
        XCTAssertEqual(up.scale, 0.9, accuracy: 1e-9)
        XCTAssertEqual(up.opacity, 0.5, accuracy: 1e-9)

        let slide = title(.slideUp)
        XCTAssertEqual(slide.layout(at: .zero, clipDuration: s(3)).offsetY, 1.2, accuracy: 1e-9)
        XCTAssertEqual(slide.layout(at: s(0.2), clipDuration: s(3)).offsetY, 0.6, accuracy: 1e-9)
        XCTAssertTrue(slide.layout(at: s(0.4), clipDuration: s(3)).isAtRest)

        let bounce = title(.bounce)
        XCTAssertEqual(bounce.layout(at: .zero, clipDuration: s(3)).offsetY, -1.5, accuracy: 1e-9)
        let offsets = stride(from: 0.0, through: 0.4, by: 0.01).map { bounce.layout(at: s($0), clipDuration: s(3)).offsetY }
        // It lands (near zero) before the end and goes back up a little: a bounce.
        let firstLanding = offsets.firstIndex { abs($0) < 0.02 }!
        XCTAssertLessThan(offsets[firstLanding...].min()!, -0.05)
        XCTAssertEqual(offsets.last!, 0, accuracy: 1e-9)
    }

    func testOutStyles() {
        let pop = title(out: .pop).layout(at: s(2.9), clipDuration: s(3))
        XCTAssertLessThan(pop.opacity, 1)
        XCTAssertNotEqual(pop.scale, 1)
        let down = title(out: .slideDown).layout(at: s(2.8), clipDuration: s(3))
        XCTAssertEqual(down.offsetY, 0.6, accuracy: 1e-9)
        XCTAssertEqual(down.opacity, 0.5, accuracy: 1e-9)
    }

    func testWordPopFollowsTiming() {
        let words = [TitleWord(text: "one", start: .zero, duration: s(0.5)),
                     TitleWord(text: "two", start: s(0.5), duration: s(0.5)),
                     TitleWord(text: "three", start: s(1.5), duration: s(0.5)),
                     TitleWord(text: "four", start: s(2), duration: s(0.5))]
        let t = title(.wordPop, inDuration: 0.2, words: words)
        let early = t.layout(at: s(0.6), clipDuration: s(3))
        XCTAssertEqual(early.words[0], TitleWordState())
        XCTAssertEqual(early.words[1].isCurrent, true)
        XCTAssertGreaterThan(early.words[1].opacity, 0)
        XCTAssertLessThan(early.words[1].scale, 1.2)
        XCTAssertEqual(early.words[2].opacity, 0)
        XCTAssertEqual(early.words[3].opacity, 0)
        XCTAssertTrue(early.isWholeAtRest)
        // In the pause before "three", "two" stays the word being said.
        let pause = t.layout(at: s(1.2), clipDuration: s(3))
        XCTAssertTrue(pause.words[1].isCurrent && pause.words[1].highlighted)
        XCTAssertTrue(pause.words[1].isSettled)
        XCTAssertEqual(pause.words[2].opacity, 0)
        let end = t.layout(at: s(2.9), clipDuration: s(3))
        XCTAssertTrue(end.isAtRest)
        XCTAssertTrue(end.words[3].isCurrent)
    }

    func testWordsSpreadEvenlyWithoutTiming() {
        let t = title(.wordPop, inDuration: 0)
        let at = { (time: Double) in t.layout(at: s(time), clipDuration: s(4)).words.map { $0.opacity } }
        XCTAssertEqual(at(0), [1, 0, 0, 0])
        XCTAssertEqual(at(1.5), [1, 1, 0, 0])
        XCTAssertEqual(at(3.5), [1, 1, 1, 1])
        // Timing that no longer matches the text (it was edited) is ignored.
        var edited = t
        edited.words = [TitleWord(text: "x", start: s(3), duration: s(1))]
        XCTAssertEqual(edited.layout(at: s(1.5), clipDuration: s(4)).words.map(\.opacity), [1, 1, 0, 0])
    }

    func testKaraoke() {
        let t = title(.karaoke, inDuration: 0.1)
        let state = t.layout(at: s(2.5), clipDuration: s(4))
        XCTAssertEqual(state.words.map(\.highlighted), [true, true, true, false])
        XCTAssertEqual(state.words.map(\.isCurrent), [false, false, true, false])
        XCTAssertEqual(state.words.map(\.opacity), [1, 1, 1, 1])
        XCTAssertEqual(state.words[2].scale, 1.12, accuracy: 1e-9)
        XCTAssertEqual(state.words[1].scale, 1)
        XCTAssertEqual(t.layout(at: s(2.0), clipDuration: s(4)).words[2].scale, 1)   // just starting to grow
    }

    func testTypewriter() {
        // Without timing: every character over the in-time.
        let t = title("ab cd", .typewriter, inDuration: 1)
        XCTAssertEqual(t.layout(at: .zero, clipDuration: s(3)).words.map(\.opacity), [0, 0])
        let half = t.layout(at: s(0.55), clipDuration: s(3))
        XCTAssertEqual(half.words.map(\.visibleCharacters), [nil, 0])
        let more = t.layout(at: s(0.75), clipDuration: s(3))
        XCTAssertEqual(more.words.map(\.visibleCharacters), [nil, 1])
        XCTAssertGreaterThan(more.words[1].nextCharacterOpacity, 0)   // the next letter fading in
        XCTAssertTrue(t.layout(at: s(1), clipDuration: s(3)).isAtRest)
        // With timing: each word typed while it is said.
        let timed = title("abcd ef", .typewriter, words: [TitleWord(text: "abcd", start: s(1), duration: s(1)),
                                                          TitleWord(text: "ef", start: s(2), duration: s(1))])
        let s1 = timed.layout(at: s(1.5), clipDuration: s(4))
        XCTAssertEqual(s1.words.map(\.visibleCharacters), [2, 0])
        XCTAssertEqual(s1.words[1].opacity, 0)
        XCTAssertEqual(timed.layout(at: s(0.5), clipDuration: s(4)).words[0].opacity, 0)
        XCTAssertTrue(timed.layout(at: s(3), clipDuration: s(4)).isAtRest)
    }

    func testPunch() {
        var t = title("we got HIM!", .punch, inDuration: 0.1,
                      words: [TitleWord(text: "we", start: .zero, duration: s(0.3)),
                              TitleWord(text: "got", start: s(0.3), duration: s(0.3)),
                              TitleWord(text: "HIM!", start: s(0.6), duration: s(0.3), emphasis: true)])
        t.emphasisColor = RGBA(1, 1, 0)
        let landing = t.layout(at: s(0.3), clipDuration: s(2))
        XCTAssertEqual(landing.words[1].scale, 1.8, accuracy: 1e-9)       // punches in from big
        XCTAssertEqual(landing.words[2].opacity, 0)
        let later = t.layout(at: s(1.5), clipDuration: s(2))
        XCTAssertTrue(later.isAtRest)
        XCTAssertEqual(later.words[2].scale, 1.15)                       // emphasised: bigger
        // A tilt of its own per word, within 5°, the same every time.
        let tilts = later.words.map(\.rotation)
        XCTAssertEqual(tilts, t.layout(at: s(1.6), clipDuration: s(2)).words.map(\.rotation))
        XCTAssertTrue(tilts.allSatisfy { abs($0) <= 5 })
        XCTAssertGreaterThan(Set(tilts).count, 1)
        // The emphasised word shakes right after landing; the others don't.
        let shaking = t.layout(at: s(0.76), clipDuration: s(2))
        XCTAssertNotEqual(shaking.words[2].offsetX, 0)
        XCTAssertEqual(shaking.words[1].offsetX, 0)
    }

    func testSplitTitleKeepsWordTiming() throws {
        var (p, _, _, _, v1, _) = makeProject()
        let t = title("one two", .wordPop, inDuration: 0,
                      words: [TitleWord(text: "one", start: .zero, duration: s(1)),
                              TitleWord(text: "two", start: s(2), duration: s(1))])
        let clip = try p.insertTitle(t, inTrack: v1, at: s(10), duration: s(4))
        let halves = try p.split(clip.id, at: s(11))
        let right = try XCTUnwrap(p.clip(halves.right))
        XCTAssertEqual(right.titleLayout(at: s(11.5))?.words.map(\.opacity), [1, 0])
        XCTAssertEqual(right.titleLayout(at: s(12))?.words.map(\.opacity), [1, 1])
        XCTAssertNil(Clip(mediaID: UUID(), start: .zero, duration: s(1)).titleLayout(at: .zero))
    }

    // MARK: Captions

    func testCaptionsCarryWordTiming() throws {
        var (p, video, _, _, v1, _) = makeProject()
        try p.append(media: video, toTrack: v1)
        let heard = [TranscribedWord(text: "Hello", start: s(1), duration: s(0.3)),
                     TranscribedWord(text: "New York", start: s(1.4), duration: s(0.6)),
                     TranscribedWord(text: "WOW!", start: s(2.1), duration: s(0.3))]
        let timed = Project.timedCaptionLines(heard, frameRate: .fps30)
        XCTAssertEqual(timed.map(\.text), Project.captionLines(heard, frameRate: .fps30).map(\.text))
        XCTAssertEqual(timed.first?.words.count, 3)
        let style = try XCTUnwrap(CaptionStyle.preset(id: "pop")).style
        let id = try p.addCaptions(timed: timed, style: style)
        let clips = try XCTUnwrap(p.track(id)).clips
        XCTAssertEqual(clips.count, 1)
        let words = try XCTUnwrap(clips[0].title?.words)
        XCTAssertEqual(words.map(\.text), ["Hello", "New", "York", "WOW!"])
        XCTAssertEqual(words.map(\.start), [s(1), s(1.4), s(1.7), s(2.1)].map { $0 - clips[0].start })
        XCTAssertEqual(words.map(\.emphasis), [false, false, false, true])
        XCTAssertEqual(clips[0].title?.animation.inStyle, .wordPop)
        // "York" shows once it is said.
        XCTAssertEqual(clips[0].titleLayout(at: s(1.6))?.words.map { $0.opacity > 0 }, [true, true, false, false])
        XCTAssertEqual(p.problems(), [])
    }

    func testCaptionWordsWhenALongWordIsCut() {
        let long = String(repeating: "x", count: 40)
        let words = Project.titleWords([TranscribedWord(text: long, start: s(1), duration: s(1))],
                                       for: "\(long.prefix(32))\n\(long.dropFirst(32))", clipStart: s(1))
        XCTAssertEqual(words.count, 2)
        XCTAssertTrue(words.allSatisfy { $0.start == .zero && $0.duration == s(1) })
        XCTAssertEqual(Project.titleWords([], for: "a b", clipStart: .zero), [])
    }

    func testRestyleCaptions() throws {
        var (p, video, _, _, v1, _) = makeProject()
        try p.append(media: video, toTrack: v1)
        let heard = [TranscribedWord(text: "Hi.", start: s(1), duration: s(0.3)),
                     TranscribedWord(text: "Bye.", start: s(3), duration: s(0.3))]
        let id = try p.addCaptions(timed: Project.timedCaptionLines(heard, frameRate: .fps30))
        let before = try XCTUnwrap(p.track(id)).clips
        let karaoke = try XCTUnwrap(CaptionStyle.preset(id: "karaoke")).style
        var style = karaoke
        style.verticalPosition = 0.3
        var history = History(p)
        try history.perform("Caption style") { try $0.restyleCaptions(trackID: id, style: style) }
        let after = try XCTUnwrap(history.project.track(id)).clips
        XCTAssertEqual(after.map(\.range), before.map(\.range))
        XCTAssertEqual(after.map { $0.title?.text }, before.map { $0.title?.text })
        XCTAssertEqual(after.map { $0.title?.words }, before.map { $0.title?.words })
        XCTAssertTrue(after.allSatisfy { $0.title?.animation.inStyle == .karaoke && $0.transform.y == 0.3 })
        XCTAssertEqual(after[0].title?.highlight, karaoke.title.highlight)
        XCTAssertTrue(history.undo())
        XCTAssertEqual(history.project, p)

        XCTAssertThrowsError(try p.restyleCaptions(trackID: v1, style: style)) {
            XCTAssertEqual($0 as? CaptionError, .noCaptionsOnTrack)
        }
        if let t = p.tracks.firstIndex(where: { $0.id == id }) { p.tracks[t].locked = true }
        XCTAssertThrowsError(try p.restyleCaptions(trackID: id, style: style))
    }
}
