import XCTest
@testable import EditorCore

final class HighlightTests: XCTestCase {
    private let sr = AnalysisSignal.standardRate

    /// Repeatable noise, −1…1.
    private struct Noise {
        var x: UInt64
        mutating func next() -> Float {
            x = x &* 6364136223846793005 &+ 1442695040888963407
            return Float(x >> 40) / Float(1 << 23) - 1
        }
    }

    /// `seconds` of quiet noise with bursts of gunfire (ten sharp shots a second) over `bursts` (in seconds).
    private func gameSound(seconds: Int, bursts: [ClosedRange<Double>], seed: UInt64 = 1) -> [Float] {
        var noise = Noise(x: seed)
        var out = [Float](repeating: 0, count: Int(Double(seconds) * sr))
        for i in out.indices { out[i] = 0.01 * noise.next() }
        for burst in bursts {
            var t = burst.lowerBound
            while t < burst.upperBound {
                let start = Int(t * sr)
                for k in 0..<Int(0.04 * sr) where start + k < out.count {
                    out[start + k] += 0.5 * noise.next() * Float(exp(-Double(k) / (0.01 * sr)))
                }
                t += 0.1
            }
        }
        return out
    }

    /// A voice: a 4-harmonic tone at `pitch(second)` Hz and `level(second)` amplitude, with breaks between words.
    private func voice(seconds: Int, pitch: (Int) -> Double, level: (Int) -> Float) -> [Float] {
        var out = [Float](repeating: 0, count: Int(Double(seconds) * sr))
        var phase = 0.0
        var noise = Noise(x: 77)
        for i in out.indices {
            let t = Double(i) / sr, s = Int(t)
            let f = pitch(s)
            phase += 2 * Double.pi * f / sr
            // Words of 0.4 s with 0.1 s gaps.
            let inWord = t.truncatingRemainder(dividingBy: 0.5) < 0.4
            var v = 0.0
            for h in 1...4 { v += sin(phase * Double(h)) / Double(h) }
            out[i] = (inWord ? level(s) * Float(v) * 0.6 : 0) + 0.002 * noise.next()
        }
        return out
    }

    private func features(_ samples: [Float], pitch: Bool, chunk: Int = 4_000) -> HighlightAudioFeatures {
        var a = HighlightAudioAnalyzer(sampleRate: sr, tracksPitch: pitch)
        var i = 0
        while i < samples.count {
            a.add(Array(samples[i..<min(samples.count, i + chunk)]))
            i += chunk
        }
        return a.finish()
    }

    // MARK: Keywords

    func testKeywordTokensAndHits() {
        XCTAssertEqual(HighlightKeywords.tokens("Let's GOOOO!!"), ["lets", "go"])
        XCTAssertEqual(HighlightKeywords.tokens("Oh mon Dieu, c'est fou"), ["oh", "mon", "dieu", "cest", "fou"])
        XCTAssertEqual(HighlightKeywords.tokens("good"), ["good"])
        func w(_ text: String, _ at: Double) -> TranscriptWord { TranscriptWord(text: text, start: s(at), duration: s(0.3)) }
        let words = [w("so", 1), w("we", 2), w("push", 3), w("oh", 10), w("my", 10.3), w("god", 10.6), w("CLUTCH!", 11),
                     w("kom", 20), w("op", 20.3), w("noooo", 30), w("let's", 40), w("gooo", 40.3), w("table", 50)]
        let hits = HighlightKeywords.standard.hits(in: words)
        XCTAssertEqual(hits.map(\.phrase), ["oh my god", "clutch", "kom op", "noooo", "lets go"])
        XCTAssertEqual(hits[0].time, s(10))
        XCTAssertEqual(hits[0].duration, s(0.9))
        XCTAssertEqual(hits[3].weight, 0.5)   // a stretched word: a hint
        XCTAssertEqual(hits[4].weight, 1)
        // Own phrases, and stretched words off.
        let own = HighlightKeywords(phrases: ["push": 0.7], stretchedWordWeight: 0)
        XCTAssertEqual(own.hits(in: words).map(\.phrase), ["push"])
    }

    // MARK: Sound

    func testAudioAnalyzerFindsShotsAndKeepsSeconds() {
        let samples = gameSound(seconds: 30, bursts: [12...14.5])
        let f = features(samples, pitch: false)
        XCTAssertEqual(f.seconds, 30)
        XCTAssertTrue(f.pitch.isEmpty)
        XCTAssertTrue(f.voiced.isEmpty)
        for s in 12...13 {
            XCTAssertGreaterThan(f.transients[s], 15, "second \(s)")
            XCTAssertGreaterThanOrEqual(f.bursts[s], 7, "second \(s)")
        }
        for s in [0, 5, 20, 29] {
            XCTAssertLessThan(f.transients[s], 6, "second \(s)")
            XCTAssertEqual(f.bursts[s], 0, "second \(s)")
        }
        XCTAssertGreaterThan(f.loudness[13], f.loudness[5] + 10)
        // A sound that is there from the very start isn't a shot.
        let steady = (0..<Int(3 * sr)).map { Float(0.5 * sin(2 * Double.pi * 440 * Double($0) / sr)) }
        XCTAssertTrue(features(steady, pitch: false).transients.allSatisfy { $0 < 0.1 })
        // The way it is fed doesn't matter.
        XCTAssertEqual(features(samples, pitch: false, chunk: 997), f)
    }

    func testPitchOfAVoice() {
        for f0 in [110.0, 180.0, 320.0] {
            let v = voice(seconds: 1, pitch: { _ in f0 }, level: { _ in 0.2 })
            let found = features(v, pitch: true)
            XCTAssertEqual(Double(found.pitch[0]), f0, accuracy: f0 * 0.04, "\(f0) Hz")
            XCTAssertGreaterThan(found.voiced[0], 0.5)
        }
        // Noise isn't voiced.
        var noise = Noise(x: 5)
        let hiss = (0..<Int(sr)).map { _ in 0.2 * noise.next() }
        XCTAssertLessThan(features(hiss, pitch: true).voiced[0], 0.2)
    }

    // MARK: Scores

    private func signals(game: [Float]? = nil, voice: [Float]? = nil, seconds: Int) -> HighlightSignals {
        HighlightSignals(mediaID: UUID(), duration: s(Double(seconds)),
                         audio: game.map { features($0, pitch: voice == nil) },
                         voice: voice.map { features($0, pitch: true) }, voiceStream: voice == nil ? nil : 1)
    }

    func testBurstsInNoiseBecomeHighlights() {
        let game = gameSound(seconds: 120, bursts: [30...32, 80...83.5])
        let sig = signals(game: game, seconds: 120)
        let scores = HighlightScorer.score(sig)
        XCTAssertEqual(scores.seconds.count, 120)
        XCTAssertNotNil(scores.parts[.action])
        XCTAssertNotNil(scores.parts[.intensity])
        XCTAssertNil(scores.parts[.keywords])
        XCTAssertGreaterThan(scores.seconds[31], 0.5)
        XCTAssertLessThan(scores.seconds[50], 0.2)
        let found = HighlightFinder.find(scores, duration: sig.duration, settings: HighlightSettings(maxCount: 5),
                                         frameRate: .fps30)
        XCTAssertEqual(found.count, 2)
        XCTAssertTrue(found[0].range.contains(s(31)))
        XCTAssertTrue(found[1].range.contains(s(82)))
        XCTAssertTrue(found[0].cues.contains(.action))
        // Padded: starts about three seconds before the shooting.
        XCTAssertLessThanOrEqual(found[0].range.start, s(28))
        XCTAssertGreaterThanOrEqual(found[0].range.start, s(25))
        XCTAssertGreaterThanOrEqual(found[0].range.end, s(34))
        for h in found {
            XCTAssertEqual(FrameRate.fps30.snap(h.range.start), h.range.start)
            XCTAssertEqual(FrameRate.fps30.snap(h.range.end), h.range.end)
        }
        // Only the best one.
        let best = HighlightFinder.find(scores, duration: sig.duration, settings: HighlightSettings(maxCount: 1))
        XCTAssertEqual(best.count, 1)
        // Inside a part of the recording only.
        let part = HighlightFinder.find(scores, duration: sig.duration, within: TimeRange(start: s(60), end: s(120)))
        XCTAssertEqual(part.count, 1)
        XCTAssertGreaterThanOrEqual(part[0].range.start, s(60))
    }

    func testVoiceExcitementAgainstTheSpeakersOwnVoice() {
        // Calm talk at 140 Hz; shouting at 280 Hz and louder over 40…43 s; the game is quiet throughout.
        let mic = voice(seconds: 90, pitch: { (40...43).contains($0) ? 280 : 140 }, level: { (40...43).contains($0) ? 0.5 : 0.08 })
        let game = gameSound(seconds: 90, bursts: [])
        let sig = signals(game: game, voice: mic, seconds: 90)
        let scores = HighlightScorer.score(sig)
        let excitement = scores.parts[.voice]!
        XCTAssertGreaterThan(excitement[41], 0.7)
        XCTAssertLessThan(excitement[20], 0.1)
        XCTAssertLessThan(excitement[70], 0.1)
        let found = HighlightFinder.find(scores, duration: sig.duration)
        XCTAssertEqual(found.count, 1)
        XCTAssertTrue(found[0].range.contains(s(41)))
        XCTAssertEqual(found[0].cues.first, .voice)
        // With the voice's weight at zero there is nothing.
        var weights = HighlightWeights.standard
        weights[.voice] = 0
        let without = HighlightScorer.score(sig, weights: weights)
        XCTAssertTrue(HighlightFinder.find(without, duration: sig.duration).allSatisfy { !$0.range.contains(s(41)) })
    }

    func testKeywordHitsScore() {
        let sig = HighlightSignals(mediaID: UUID(), duration: s(60))
        let words = [TranscriptWord(text: "clutch", start: s(25.2), duration: s(0.4)),
                     TranscriptWord(text: "okay", start: s(40), duration: s(0.4))]
        let hits = HighlightKeywords.standard.hits(in: words)
        let scores = HighlightScorer.score(sig, keywordHits: hits)
        XCTAssertEqual(scores.parts.keys.sorted { $0.rawValue < $1.rawValue }, [.keywords])
        XCTAssertGreaterThan(scores.seconds[25], 0.5)
        let found = HighlightFinder.find(scores, duration: sig.duration)
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found[0].keywords, ["clutch"])
        XCTAssertTrue(found[0].summary.contains("clutch"))
        XCTAssertTrue(found[0].range.contains(s(25)))
    }

    func testRegionChangeFromTheKillFeed() {
        // A 20 × 10 region: dark, then a bright line of "text" appears at 7 s (and goes at 12 s).
        var acc = HighlightVideoAccumulator()
        let hist = [Float](repeating: 1, count: 16)
        for f in 0..<(20 * 8) {
            let t = Double(f) / 8
            var luma = [UInt8](repeating: 20, count: 200)
            if t >= 7 && t < 12 { for x in stride(from: 0, to: 20, by: 2) { luma[100 + x] = 230 } }
            acc.add(time: s(t), histogram: hist, region: luma, regionWidth: 20)
        }
        let v = acc.finish(seconds: 20)
        XCTAssertEqual(v.region.count, 20)
        XCTAssertEqual(v.motion.count, 20)
        XCTAssertGreaterThan(v.region[7], 0.3)
        XCTAssertLessThan(v.region[3], 0.01)
        XCTAssertLessThan(v.region[12], v.region[7])   // it going counts less than it coming
        let sig = HighlightSignals(mediaID: UUID(), duration: s(20), video: v, region: .topRightFeed)
        let scores = HighlightScorer.score(sig)
        XCTAssertGreaterThan(scores.parts[.region]![7], 0.9)
        // Motion from a file read for scene detection.
        var b = SceneSignalBuilder(mediaID: UUID(), range: TimeRange(start: .zero, duration: s(4)))
        for f in 0..<120 {
            var h = [Float](repeating: 1, count: 16)
            if f >= 60 && f < 90 { h[f % 16] = 40 }   // busy in the third second
            b.add(time: FrameRate.fps30.time(ofFrame: Int64(f)), histogram: h)
        }
        let fromScenes = HighlightVideoFeatures(scenes: b.finish(), seconds: 5)
        XCTAssertEqual(fromScenes.motion.count, 5)
        XCTAssertGreaterThan(fromScenes.motion[2], fromScenes.motion[0] + 0.1)
        XCTAssertEqual(fromScenes.motion[4], 0)
        XCTAssertTrue(fromScenes.region.isEmpty)
        // Without a region: none.
        var plain = HighlightVideoAccumulator()
        plain.add(time: .zero, histogram: hist)
        XCTAssertTrue(plain.finish().region.isEmpty)
        // The rect in pixels.
        let px = HighlightRegion.topRightFeed.pixelBounds(width: 256, height: 144)
        XCTAssertEqual(px.x.lowerBound, 174)
        XCTAssertEqual(px.y.upperBound, 35)
        let odd = HighlightRegion(x: 1.5, y: -1, width: 3, height: .nan).clamped
        XCTAssertEqual(odd.x, 0.98)
        XCTAssertEqual(odd.y, 0)
        XCTAssertEqual(odd.width, 0.02, accuracy: 1e-9)
        XCTAssertEqual(odd.height, 1)
    }

    // MARK: Picking

    private func scores(_ peaks: [Int: Double], count: Int = 120) -> HighlightScores {
        var x = [Double](repeating: 0.05, count: count)
        for (i, v) in peaks { x[i] = v }
        return HighlightScores(seconds: x, parts: [:])
    }

    func testMergingAndPadding() {
        let set = HighlightSettings(padBefore: s(3), padAfter: s(2), minLength: s(4), maxLength: s(30), mergeGap: s(3),
                                    maxCount: nil, threshold: 0.5)
        // 10 and 14 are near (they join), 60 is alone, 100 is weak.
        let found = HighlightFinder.find(scores([10: 0.9, 14: 0.7, 60: 0.8, 100: 0.3]), duration: s(120), settings: set)
        XCTAssertEqual(found.map(\.range), [TimeRange(start: s(7), end: s(17)), TimeRange(start: s(57), end: s(63))])
        XCTAssertEqual(found[0].peak, s(10.5))
        XCTAssertEqual(found[0].score, 0.9)
        // No gap allowed: two.
        var apart = set
        apart.mergeGap = .zero
        apart.padBefore = .zero; apart.padAfter = .zero; apart.minLength = s(1)
        XCTAssertEqual(HighlightFinder.find(scores([10: 0.9, 14: 0.7]), duration: s(120), settings: apart).map(\.range),
                       [TimeRange(start: s(10), end: s(11)), TimeRange(start: s(14), end: s(15))])
        // At most one: the best.
        var one = set
        one.maxCount = 1
        XCTAssertEqual(HighlightFinder.find(scores([10: 0.6, 60: 0.8]), duration: s(120), settings: one).map(\.peak), [s(60.5)])
        // At the very start and end: kept inside the recording, still the minimum length.
        let edges = HighlightFinder.find(scores([0: 0.9, 119: 0.9]), duration: s(120), settings: set)
        XCTAssertEqual(edges.map(\.range), [TimeRange(start: .zero, end: s(4)), TimeRange(start: s(116), end: s(120))])
        // A long loud stretch is cut to the maximum around its peak.
        var long = [Int: Double]()
        for i in 20..<80 { long[i] = 0.7 }
        long[50] = 0.95
        var short = set
        short.maxLength = s(10)
        let cut = HighlightFinder.find(scores(long), duration: s(120), settings: short)
        XCTAssertEqual(cut.count, 1)
        XCTAssertEqual(cut[0].range.duration, s(10))
        XCTAssertTrue(cut[0].range.contains(s(50.5)))
        // Two near peaks that don't fit in one stay apart and never overlap.
        var tight = set
        tight.maxLength = s(6)
        let pair = HighlightFinder.find(scores([10: 0.9, 13: 0.8]), duration: s(120), settings: tight)
        for (a, b) in zip(pair, pair.dropFirst()) { XCTAssertLessThanOrEqual(a.range.end, b.range.start) }
        // Nothing above the threshold: none.
        XCTAssertTrue(HighlightFinder.find(scores([:]), duration: s(120), settings: set).isEmpty)
        XCTAssertTrue(HighlightFinder.find(HighlightScores(seconds: [], parts: [:]), duration: s(10)).isEmpty)
        // The automatic threshold stays in bounds.
        XCTAssertEqual(HighlightFinder.automaticThreshold([Double](repeating: 0, count: 10)), 0.25)
        XCTAssertEqual(HighlightFinder.automaticThreshold([0, 1, 0, 1]), 0.8)
    }

    func testActions() {
        for id in ["markers.addHighlightMarkers", "media.highlightSubclips", "sequence.assembleHighlights"] {
            XCTAssertEqual(ActionSpec.find(id)?.effect, .background, id)
        }
    }

    func testSettingsAreClamped() {
        let odd = HighlightSettings(padBefore: s(-4), padAfter: s(100), minLength: s(50), maxLength: s(20), mergeGap: s(-1),
                                    maxCount: 0, threshold: 3).clamped
        XCTAssertEqual(odd.padBefore, .zero)
        XCTAssertEqual(odd.padAfter, s(30))
        XCTAssertEqual(odd.minLength, s(20))
        XCTAssertEqual(odd.mergeGap, .zero)
        XCTAssertEqual(odd.maxCount, 1)
        XCTAssertEqual(odd.threshold, 1)
        var w = HighlightWeights.standard
        w[.motion] = -3
        XCTAssertEqual(w[.motion], 0)
    }

    func testSignalsAreSavedAndRead() throws {
        let sig = HighlightSignals(mediaID: UUID(), duration: s(3.5),
                                   audio: HighlightAudioFeatures(loudness: [-40, -30, -20, -35], transients: [0, 3, 12, 0],
                                                                 bursts: [0, 0, 4, 0]),
                                   video: HighlightVideoFeatures(motion: [0, 0.1, 0.2, 0], region: [0, 0, 0.5, 0]),
                                   region: .topLeftFeed)
        XCTAssertEqual(sig.seconds, 4)
        let back = try JSONDecoder().decode(HighlightSignals.self, from: JSONEncoder().encode(sig))
        XCTAssertEqual(back, sig)
    }

    // MARK: In the project

    private func project() -> (Project, media: UUID, clip: UUID) {
        var p = Project(name: "Highlights", settings: ProjectSettings(width: 1920, height: 1080, frameRate: .fps30))
        let rec = MediaItem(name: "Ranked game", kind: .video, fileName: "rec.mp4", duration: s(600), width: 1920, height: 1080,
                            frameRate: .fps60, hasAudio: true)
        p.media = [rec]
        let clip = try! p.insert(media: rec.id, inTrack: p.tracks[0].id, at: s(10))
        return (p, rec.id, clip.id)
    }

    private let picks = [Highlight(range: TimeRange(start: s(30), end: s(40)), peak: s(33), score: 0.9, cues: [.action]),
                         Highlight(range: TimeRange(start: s(100), end: s(108)), peak: s(104), score: 0.7, cues: [.voice],
                                   keywords: ["ace"])]

    func testHighlightMarkersFollowTheClip() throws {
        var (p, media, clip) = project()
        // Trim the clip so it shows the recording from 35 s on, at 45 s of the timeline.
        try p.trimStart(clip, to: s(45))
        let c = p.clip(clip)!
        XCTAssertEqual(c.sourceStart, s(35))
        let added = try p.addHighlightMarkers(picks, mediaID: media)
        XCTAssertEqual(added.map(\.name), ["Highlight 1", "Highlight 2"])
        // The first highlight starts before the clip does: its marker is at what the clip shows of it.
        XCTAssertEqual(added[0].time, s(45))
        XCTAssertEqual(added[1].time, s(110))
        XCTAssertEqual(added[0].color, .red)
        // Again: nothing new.
        XCTAssertThrowsError(try p.addHighlightMarkers(picks, mediaID: media)) { XCTAssertEqual($0 as? HighlightError, .notOnTimeline) }
        XCTAssertThrowsError(try p.addHighlightMarkers([], mediaID: media))
        XCTAssertThrowsError(try p.addHighlightMarkers(picks, mediaID: UUID()))
        XCTAssertEqual(p.problems(), [])
    }

    func testHighlightSubclipsInABin() throws {
        var (p, media, _) = project()
        let made = try p.makeHighlightSubclips(picks, mediaID: media)
        XCTAssertEqual(made.subclips.count, 2)
        XCTAssertEqual(p.panel.bin(made.bin!)?.name, "Highlights")
        XCTAssertEqual(made.subclips.map { p.panel.subclip($0)?.name }, ["Highlight 1", "Highlight 2"])
        XCTAssertEqual(p.panel.subclip(made.subclips[1])?.range, picks[1].range)
        // Again: a second bin beside it.
        let again = try p.makeHighlightSubclips(picks, mediaID: media)
        XCTAssertEqual(p.panel.bin(again.bin!)?.name, "Highlights 2")
        XCTAssertThrowsError(try p.makeHighlightSubclips([], mediaID: media))
    }

    func testAssembleHighlightsInANewSequence() throws {
        var (p, media, _) = project()
        let before = p.tracks
        let id = try p.assembleHighlights(picks, mediaID: media, crossfade: s(0.5))
        XCTAssertEqual(p.tracks, before)   // the main timeline is untouched
        let seq = try XCTUnwrap(p.nestedSequence(id))
        XCTAssertEqual(seq.name, "Ranked game highlights")
        XCTAssertEqual(p.mediaItem(id)?.kind, .sequence)
        let video = try XCTUnwrap(seq.tracks.first { $0.kind == .video })
        let audio = try XCTUnwrap(seq.tracks.first { $0.kind == .audio })
        XCTAssertEqual(video.clips.map(\.start), [.zero, s(10)])
        XCTAssertEqual(video.clips.map(\.duration), [s(10), s(8)])
        XCTAssertEqual(video.clips.map(\.sourceStart), [s(30), s(100)])
        XCTAssertEqual(audio.clips.map(\.sourceStart), [s(30), s(100)])
        XCTAssertEqual(audio.clips.map(\.linkID), video.clips.map(\.linkID))
        XCTAssertNil(video.clips[0].transitionIn)
        XCTAssertEqual(video.clips[1].transitionIn?.kind, .crossDissolve)
        XCTAssertEqual(video.clips[1].transitionIn?.duration, s(0.5))
        XCTAssertNotNil(audio.clips[1].transitionIn)
        XCTAssertEqual(p.mediaItem(id)?.duration, s(18))
        XCTAssertEqual(p.mediaItem(media)?.duration, s(600))   // the recording's own length is back
        XCTAssertEqual(p.problems(), [])
        // Named, without crossfades.
        let plain = try p.assembleHighlights(picks, mediaID: media, name: "Montage")
        XCTAssertEqual(p.nestedSequence(plain)?.name, "Montage")
        XCTAssertNil(p.nestedSequence(plain)?.tracks[0].clips[1].transitionIn)
        // Placed on the timeline like any sequence.
        XCTAssertNoThrow(try p.insert(media: plain, inTrack: p.tracks[0].id, at: s(700)))
        XCTAssertEqual(p.problems(), [])
        // Errors.
        XCTAssertThrowsError(try p.assembleHighlights([], mediaID: media))
        XCTAssertThrowsError(try p.assembleHighlights(picks, mediaID: UUID()))
        let outside = [Highlight(range: TimeRange(start: s(700), end: s(710)), peak: s(705), score: 1)]
        XCTAssertThrowsError(try p.assembleHighlights(outside, mediaID: media)) { XCTAssertEqual($0 as? HighlightError, .noHighlights) }
    }
}
