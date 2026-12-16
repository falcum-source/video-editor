import XCTest
@testable import EditorCore

/// Captions and titles move smoothly: sampled at 60 frames a second (and much finer), nothing they draw jumps from
/// one frame to the next, for every caption look, with quick speech, a pause and slow words.
final class TitleSmoothnessTests: XCTestCase {
    /// Quick speech (120 ms words), ordinary words, a pause and a long last word.
    static let timing: [(String, Double, Double)] = [
        ("we", 0.1, 0.22), ("got", 0.32, 0.12), ("HIM!", 0.44, 0.12), ("right", 0.56, 0.3),
        ("there", 0.86, 0.2), ("after", 1.5, 0.35), ("the", 1.85, 0.14), ("break", 1.99, 0.6),
    ]
    /// Gabbled: words of 60 and 45 ms, faster than frames can show smoothly; nothing may leap all the same.
    static let gabbled: [(String, Double, Double)] = [
        ("we", 0.1, 0.25), ("got", 0.35, 0.06), ("HIM!", 0.41, 0.045), ("right", 0.455, 0.3),
        ("there", 0.8, 0.2), ("after", 1.5, 0.35), ("the", 1.85, 0.1), ("break", 1.95, 0.6),
    ]
    static let clip = 3.0

    func caption(_ preset: CaptionPreset, timed: Bool = true,
                 timing: [(String, Double, Double)] = timing) -> TitleContent {
        var t = preset.style.title
        t.text = timing.map(\.0).joined(separator: " ")
        if timed {
            t.words = timing.map {
                TitleWord(text: $0.0, start: s($0.1), duration: s($0.2), emphasis: TitleContent.isEmphatic($0.0))
            }
        }
        return t
    }

    /// Everything drawn, as numbers in comparable units: opacities, highlight amounts and typed share 0…1; scale,
    /// offsets in letter sizes; turns in tenths of a right angle... (degrees / 20); the box as where it is along the
    /// words and how grown it is.
    func measure(_ f: TitleFrameState, counts: [Int]) -> [Double] {
        var out = [f.opacity, f.scale, f.offsetX, f.offsetY]
        for (i, w) in f.words.enumerated() {
            // A word being typed shows only as much as its first letter while none is typed in full.
            out.append(w.visibleCharacters == 0 ? w.opacity * w.nextCharacterOpacity : w.opacity)
            out.append(w.highlight)
            // How a word moves only counts while it shows.
            let shows = w.opacity > 0.001 && (w.visibleCharacters != 0 || w.nextCharacterOpacity > 0.001)
            out += shows ? [w.scale, w.offsetX, w.offsetY, w.rotation / 20] : [.nan, .nan, .nan, .nan]
            let typed = w.visibleCharacters.map { Double($0) + w.nextCharacterOpacity } ?? Double(counts[i])
            out.append(shows ? typed / Double(max(counts[i], 1)) : .nan)
        }
        if let b = f.box {
            let from = Double(b.from ?? b.to)
            out += [from + (Double(b.to) - from) * b.progress, b.from == nil ? b.progress : 1]
        } else {
            out += [.nan, 0]
        }
        return out
    }

    /// The biggest change of any one value from a frame to the next, sampling every `step` seconds over the clip.
    func biggestStep(_ t: TitleContent, step: Double) -> (Double, Double) {
        let text = t.displayText
        let counts = TitleContent.wordRanges(in: text).map { text[$0].count }
        var biggest = 0.0, at = 0.0
        var last: [Double]?
        var time = 0.0
        while time <= Self.clip - step {
            let now = measure(t.layout(at: s(time), clipDuration: s(Self.clip)), counts: counts)
            if let last {
                for (a, b) in zip(last, now) where a.isFinite && b.isFinite && abs(a - b) > biggest {
                    biggest = abs(a - b); at = time
                }
            }
            last = now
            time += step
        }
        return (biggest, at)
    }

    /// What one frame may change at 60 frames a second. Short fades and pops (0.1–0.2 s) are a few frames long,
    /// so a frame can move a fair way; punchy looks move fast on purpose (Gamer punch lands in 0.12 s from nearly
    /// twice the size), but never in one leap.
    func bound(_ id: String) -> Double {
        switch id {
        case "gamerPunch": return 0.75
        // Letters come at typing speed (up to about one a frame), each fading in as quickly.
        case "typewriter": return 1
        default: return 0.6
        }
    }

    /// Whether anything leaps: sampled four times finer, the biggest change from frame to frame shrinks with it
    /// for anything that moves continuously (a jump stays the same size however finely it is sampled).
    func assertContinuous(_ t: TitleContent, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        let fine = biggestStep(t, step: 1.0 / 480)
        let finer = biggestStep(t, step: 1.0 / 1920)
        XCTAssertLessThan(finer.0, fine.0 * 0.5 + 1e-3, "\(what) leaps at \(finer.1) s", file: file, line: line)
    }

    func testEveryCaptionLookMovesWithoutJumps() {
        // Word snap cuts each word in at full strength on purpose (the game-dialogue look); it has its own tests.
        for preset in CaptionStyle.presets where preset.style.title.animation.inStyle != .wordSnap {
            for timed in [true, false] {
                let t = caption(preset, timed: timed)
                let frame = biggestStep(t, step: 1.0 / 60)
                XCTAssertLessThan(frame.0, bound(preset.id), "\(preset.id) timed: \(timed) at \(frame.1) s")
                assertContinuous(t, "\(preset.id) timed: \(timed)")
            }
            assertContinuous(caption(preset, timing: Self.gabbled), "\(preset.id) gabbled")
        }
    }

    func testEveryInStyleMovesWithoutJumps() {
        // Word snap cuts each word in at full strength on purpose (the owner's reference style); its words' snap is
        // checked in CaptionReferenceStyleTests.
        for (n, style) in TextAnimationStyle.allCases.enumerated() where style != .wordSnap {
            for out in [TextOutStyle.allCases[n % TextOutStyle.allCases.count]] {
                var t = TitleContent(text: Self.timing.map(\.0).joined(separator: " "),
                                     animation: TitleAnimation(inStyle: style, outStyle: out,
                                                               inDuration: s(0.3), outDuration: s(0.3)))
                t.highlight = RGBA(1, 1, 0)
                t.highlightBackground = RGBA(0.5, 0.2, 1)
                t.emphasisColor = RGBA(1, 0.5, 0)
                t.words = Self.gabbled.map { TitleWord(text: $0.0, start: s($0.1), duration: s($0.2), emphasis: $0.0 == "HIM!") }
                assertContinuous(t, "\(style) / \(out)")
            }
        }
    }

    func testHighlightCrossfades() {
        var t = caption(CaptionStyle.preset(id: "pop")!)
        t.animation.inStyle = .none
        // "there" (word 4) ends being said when "after" starts at 1.5 s: one fades out while the other fades in.
        let before = t.layout(at: s(1.49), clipDuration: s(3)).words
        XCTAssertEqual(before[4].highlight, 1)
        XCTAssertEqual(before[5].highlight, 0)
        let mid = t.layout(at: s(1.55), clipDuration: s(3)).words
        XCTAssertGreaterThan(mid[4].highlight, 0.05); XCTAssertLessThan(mid[4].highlight, 0.95)
        XCTAssertGreaterThan(mid[5].highlight, 0.05); XCTAssertLessThan(mid[5].highlight, 0.95)
        XCTAssertTrue(mid[5].isCurrent)
        let after = t.layout(at: s(1.61), clipDuration: s(3)).words
        XCTAssertEqual(after[4].highlight, 0)
        XCTAssertEqual(after[5].highlight, 1)
        // Rising, eased: quick then slowing, never going back.
        let rise = stride(from: 1.5, through: 1.6, by: 0.005).map { t.layout(at: s($0), clipDuration: s(3)).words[5].highlight }
        XCTAssertEqual(rise, rise.sorted())
        XCTAssertLessThan(rise[1] - rise[0], rise[10] - rise[9])      // gentle start
        XCTAssertLessThan(rise[20] - rise[19], rise[10] - rise[9])    // gentle stop
        // A word said in 120 ms still lights up fully before the next.
        let quick = t.layout(at: s(0.32 + 0.075), clipDuration: s(3)).words[1].highlight
        XCTAssertEqual(quick, 1, accuracy: 1e-9)
        // Only one word is ever mostly highlighted, and at most two are lit at all.
        for time in stride(from: 0.0, to: 3, by: 1.0 / 240) {
            let lit = t.layout(at: s(time), clipDuration: s(3)).words.map(\.highlight)
            XCTAssertLessThanOrEqual(lit.filter { $0 > 0 }.count, 2, "at \(time)")
            XCTAssertLessThanOrEqual(lit.filter { $0 >= 0.5 }.count, 2)
        }
    }

    func testKaraokeKeepsWordsLitAndSettles() {
        let t = caption(CaptionStyle.preset(id: "karaoke")!)
        let late = t.layout(at: s(2.8), clipDuration: s(3)).words
        XCTAssertTrue(late.allSatisfy { $0.highlight == 1 })
        // "break" grew while said; "the" settled back gently after it, not at once.
        let justAfter = t.layout(at: s(1.97), clipDuration: s(3)).words[6].scale
        XCTAssertGreaterThan(justAfter, 1.05)
        XCTAssertEqual(t.layout(at: s(2.3), clipDuration: s(3)).words[6].scale, 1, accuracy: 1e-9)
        XCTAssertGreaterThan(t.layout(at: s(2.3), clipDuration: s(3)).words[7].scale, 1.1)
        // The page comes in rather than cutting.
        let start = t.layout(at: .zero, clipDuration: s(3))
        XCTAssertEqual(start.opacity, 0)
        XCTAssertTrue(t.layout(at: s(0.2), clipDuration: s(3)).isWholeAtRest)
        let page = stride(from: 0.0, through: 0.16, by: 0.01).map { t.layout(at: s($0), clipDuration: s(3)).opacity }
        XCTAssertEqual(page, page.sorted())
    }

    func testBoxGlidesFromWordToWord() {
        let t = caption(CaptionStyle.preset(id: "wordBox")!)
        XCTAssertNil(t.layout(at: s(0.05), clipDuration: s(3)).box)          // nothing said yet
        let first = t.layout(at: s(0.1), clipDuration: s(3)).box
        XCTAssertEqual(first, TitleHighlightBox(from: nil, to: 0, progress: 0))  // grows in on the first word
        let gliding = t.layout(at: s(1.55), clipDuration: s(3)).box!
        XCTAssertEqual(gliding.from, 4); XCTAssertEqual(gliding.to, 5)
        XCTAssertGreaterThan(gliding.progress, 0.3); XCTAssertLessThan(gliding.progress, 1)
        XCTAssertEqual(t.layout(at: s(1.7), clipDuration: s(3)).box!.progress, 1)
        // Ease-out: most of the way early on.
        let glide = stride(from: 1.5, through: 1.64, by: 0.01).map { t.layout(at: s($0), clipDuration: s(3)).box!.progress }
        XCTAssertEqual(glide, glide.sorted())
        XCTAssertGreaterThan(glide[4], 0.6)
        XCTAssertGreaterThan(glide[1] - glide[0], glide[10] - glide[9])
        // A quick word: the glide to it ends before the next word starts.
        let quick = t.layout(at: s(0.44 - 0.001), clipDuration: s(3)).box!
        XCTAssertEqual(quick.to, 1)
        XCTAssertEqual(quick.progress, 1, accuracy: 1e-9)
    }

    func testDrawingCopyKeepsCacheKeysSteady() {
        // A title without a highlight colour or box draws the same picture all through a crossfade.
        var plain = caption(CaptionStyle.preset(id: "clean")!)
        plain.animation = .none
        let a = plain.layout(at: s(1.52), clipDuration: s(3)).forDrawing(plain)
        let b = plain.layout(at: s(1.58), clipDuration: s(3)).forDrawing(plain)
        XCTAssertEqual(a, b)
        XCTAssertNil(a.box)
        // With them, blends are kept (in fine steps).
        let boxed = caption(CaptionStyle.preset(id: "wordBox")!)
        let c = boxed.layout(at: s(1.52), clipDuration: s(3)).forDrawing(boxed)
        XCTAssertNotNil(c.box)
        XCTAssertEqual(c.box!.progress * 256, (c.box!.progress * 256).rounded())
    }

    func testColoursBlend() {
        let white = RGBA.white, yellow = RGBA(1, 0.8, 0)
        XCTAssertEqual(white.mixed(with: yellow, amount: 0), white)
        XCTAssertEqual(white.mixed(with: yellow, amount: 1), yellow)
        XCTAssertEqual(white.mixed(with: yellow, amount: 0.5).green, 0.9, accuracy: 1e-9)
        XCTAssertEqual(white.mixed(with: yellow, amount: 7), yellow)
    }
}
