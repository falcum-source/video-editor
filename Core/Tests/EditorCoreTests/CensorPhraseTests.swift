import XCTest
@testable import EditorCore

final class CensorPhraseTests: XCTestCase {
    func testIndexRetainsShortTailsOfEarlierPhrasesOnReusedClips() throws {
        let media = MediaItem(name: "Room", kind: .audio, fileName: "room.wav", duration: s(300), hasAudio: true)
        var project = Project(name: "Repeated tails")
        project.media = [media]
        let clips = [0, 130, 133, 134].enumerated().map { index, offset in
            Clip(mediaID: media.id, start: s(Double(index)), duration: s(1), sourceStart: s(Double(offset)))
        }
        project.tracks = [Track(kind: .audio, name: "Mic", clips: clips)]
        var words = (0..<256).map { TranscriptWord(text: "ok", start: s(Double($0)), duration: s(1)) }
        // The phrase ends six seconds past the 128-word boundary. Each
        // repeated cut holds less than half a word and still needs review.
        words[126] = TranscriptWord(text: "red flag", start: s(126), duration: s(8))
        let files = [media.id: Transcript(mediaID: media.id, locale: "en", words: words)]
        let cleanup = CaptionCleanup(profanity: .hide, extraProfanity: ["red flag"])
        let hits = project.censorHits(files, cleanup: cleanup)
        XCTAssertEqual(hits.map(\.clipID), [clips[1].id, clips[2].id])
        XCTAssertEqual(hits.map(\.range), [clips[1].range, clips[2].range])
        XCTAssertFalse(project.timelineWords(files).contains { $0.index == 126 })
    }

    private func clean(_ text: String, using rules: CaptionCleanup) -> String? {
        let heard = TranscribedWord(text: text, start: .zero, duration: s(2))
        return Project.cleanedCaptionWords([heard], cleanup: rules).first?.text
    }

    func testAllowOnlyTheNamedSpanIncludingOverlappingExceptions() {
        let rules = CaptionCleanup(profanity: .hide, extraProfanity: ["red", "blue", "flag", "blue flag"],
                                   allowedWords: ["red flag", "flag blue"])
        XCTAssertEqual(clean("red red flag blue flag red", using: rules), "*** red flag blue **** ***")
        XCTAssertEqual(clean("red flag; RÉD — flag red", using: rules), "red flag; RÉD — flag ***")
        XCTAssertEqual(clean("blue red flag blue", using: rules), "**** red flag blue")
        XCTAssertEqual(clean("red signal flag", using: rules), "*** signal ****")
        XCTAssertEqual(clean("redflag", using: rules), "redflag")
        XCTAssertFalse(rules.isProfane("red flag"))
        XCTAssertTrue(rules.isProfane("red red flag"))
    }

    func testPhraseIsNotAnAliasForOneWordAndCanOverlapItself() {
        let flag = CaptionCleanup(profanity: .hide, extraProfanity: ["red flag", "echo echo"])
        XCTAssertEqual(clean("redflag echoecho", using: flag), "redflag echoecho")
        XCTAssertEqual(clean("RED — flag echo echo echo", using: flag), "*** — **** **** **** ****")
        let except = CaptionCleanup(profanity: .hide, extraProfanity: ["redflag", "red flag"],
                                     allowedWords: ["red flag"])
        XCTAssertEqual(clean("redflag", using: except), "*******")
        XCTAssertEqual(clean("now red flag here", using: except), "now red flag here")
        XCTAssertTrue(flag.isProfane("red flag"))
    }

    func testNoPhraseBridgesAnotherSegmentSpeakerOrPause() throws {
        let rules = CaptionCleanup(profanity: .hide, extraProfanity: ["red flag"])
        var (p, id, _, _, _, _) = makeProject()
        p.tracks[0].clips = [Clip(mediaID: id, start: .zero, duration: s(8))]
        for (start, speaker) in [(0.5, 0), (1.0, 0), (1.0, 1), (4.0, 0), (7.0, 1)] {
            let first = TranscriptWord(text: "red", start: .zero, duration: s(1), speaker: 0)
            let second = TranscriptWord(text: "flag", start: s(start), duration: s(1), speaker: speaker)
            let files = [id: Transcript(mediaID: id, locale: "en", words: [first, second])]
            XCTAssertTrue(p.censorHits(files, cleanup: rules).isEmpty)
            let heard = Project.captionWords(p.timelineWords(files))
            XCTAssertTrue(Project.profanityRanges(heard, cleanup: rules).isEmpty)
            XCTAssertEqual(Project.cleanedCaptionWords(heard, cleanup: rules), heard)
        }
    }

    func testRepeatedWordsOnTimedCaptionsKeepTheirOwnOccurrences() throws {
        for rules in [CaptionCleanup(profanity: .hide, extraProfanity: ["red flag"]),
                      CaptionCleanup(profanity: .hide, extraProfanity: ["red", "flag"], allowedWords: ["red flag"])] {
            var (p, id, _, _, _, _) = makeProject()
            let clip = Clip(mediaID: id, start: .zero, duration: s(4))
            p.tracks[0].clips = [clip]
            let word = TranscriptWord(text: "red red flag red", start: s(1), duration: s(2), speaker: 0)
            let files = [id: Transcript(mediaID: id, locale: "en", words: [word])]
            let hit = try XCTUnwrap(p.censorHits(files, cleanup: rules).first)
            let heard = Project.captionWords([hit])
            let track = try p.addCaptions(timed: [TimedCaption(text: word.text, range: hit.range, words: heard)])
            let split = try p.addCaptions(timed: word.text.split(separator: " ").enumerated().map { i, token in
                let start = s(1 + Double(i) / 2)
                let w = TranscribedWord(text: String(token), start: start, duration: s(0.5), speaker: 1)
                return TimedCaption(text: w.text, range: TimeRange(start: start, duration: w.duration), words: [w])
            })
            try p.autoCensor(files, choices: [hit.id: .mute], cleanup: rules, pitch: 880, level: 1)
            let expected = try XCTUnwrap(clean(word.text, using: rules))
            XCTAssertEqual(p.track(track)?.clips.first?.title?.text, expected)
            XCTAssertEqual(p.track(split)?.clips.compactMap(\.title).flatMap(\.words).map(\.text).joined(separator: " "), expected)
            XCTAssertEqual(p.clip(clip.id)?.censors?.map(\.source), [word.range])
            XCTAssertTrue(p.problems().isEmpty)
        }
    }

    func testOriginalSlotsSurviveCutsAndReverseWithoutExtendingAudio() throws {
        for reverse in [false, true] {
            var (p, id, _, _, _, _) = makeProject()
            let rules = CaptionCleanup(profanity: .hide, extraProfanity: ["red flag"])
            var clip = Clip(mediaID: id, start: .zero, duration: s(4))
            clip.reversed = reverse
            p.tracks[0].clips = [clip]
            let word = TranscriptWord(text: "red red flag red", start: s(1), duration: s(2))
            let files = [id: Transcript(mediaID: id, locale: "en", words: [word])]
            let heard = Project.captionWords(p.timelineWords(files))
            let track = try p.addCaptions(timed: [TimedCaption(text: word.text, range: word.range, words: heard)])
            _ = try p.split(clip.id, at: s(2))
            let hits = p.censorHits(files, cleanup: rules)
            XCTAssertEqual(hits.map(\.range), [TimeRange(start: s(1), end: s(2)), TimeRange(start: s(2), end: s(3))])
            let all = Dictionary(uniqueKeysWithValues: hits.map { ($0.id, WordCensor.Sound.mute) })
            try p.autoCensor(files, choices: all, cleanup: rules, pitch: 880, level: 1)
            XCTAssertEqual(p.track(track)?.clips.first?.title?.text, "red *** **** red")
            for hit in hits {
                let cut = try XCTUnwrap(p.clip(hit.clipID))
                XCTAssertEqual(cut.censors?.first?.interval(in: cut), hit.range)
            }
            var allowed = rules
            allowed.allowedWords = ["red flag"]
            XCTAssertTrue(p.censorHits(files, cleanup: allowed).isEmpty)
            XCTAssertEqual(p.previousCensors(files, cleanup: allowed).count, 2)
        }
    }

    func testOverlappingHitsOnDifferentClipsDoNotShareAnException() throws {
        var (p, id, _, _, _, _) = makeProject()
        let other = MediaItem(name: "Mic 2", kind: .audio, fileName: "mic.m4a", duration: s(3), hasAudio: true)
        p.media.append(other)
        let first = Clip(mediaID: id, start: .zero, duration: s(3))
        let second = Clip(mediaID: other.id, start: .zero, duration: s(3))
        p.tracks[0].clips = [first]
        p.tracks.append(Track(kind: .audio, name: "Mic", clips: [second]))
        let rules = CaptionCleanup(profanity: .hide, extraProfanity: ["red"], allowedWords: ["red flag"])
        let phrase = TranscriptWord(text: "red flag red", start: .zero, duration: s(3), speaker: 0)
        let reply = TranscriptWord(text: "red", start: s(0.3), duration: s(0.4), speaker: 1)
        let files = [id: Transcript(mediaID: id, locale: "en", words: [phrase]),
                     other.id: Transcript(mediaID: other.id, locale: "en", words: [reply])]
        let hits = p.censorHits(files, cleanup: rules)
        let selected = try XCTUnwrap(hits.first { $0.clipID == first.id })
        let caption = TimedCaption(text: phrase.text, range: phrase.range, words: Project.captionWords([selected]))
        let track = try p.addCaptions(timed: [caption])
        var skipped = p
        try skipped.autoCensor(files, choices: [selected.id: .mute], cleanup: rules, pitch: 880, level: 1)
        XCTAssertEqual(skipped.track(track)?.clips.first?.title?.text, "red flag ***")
        XCTAssertNil(skipped.clip(second.id)?.censors)
        // A different recording may reuse speaker IDs. No provenance ties
        // this title to one of the two voices, so a positive match wins.
        let all = Dictionary(uniqueKeysWithValues: hits.map { ($0.id, WordCensor.Sound.mute) })
        try p.autoCensor(files, choices: all, cleanup: rules, pitch: 880, level: 1)
        XCTAssertEqual(p.track(track)?.clips.first?.title?.text, "*** flag ***")
        XCTAssertEqual(p.clip(second.id)?.censors?.map(\.source), [reply.range])
    }
}
