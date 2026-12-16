import EditorCore
import XCTest
@testable import Editor

final class CensorReviewTests: XCTestCase {
    private let rules = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])

    func testFragmentScopeRetainsOtherChoicesButNeverAppliesThem() throws {
        var p = Project(name: "Interview")
        let media = MediaItem(name: "Mic", kind: .audio, fileName: "mic.wav", duration: Time(seconds: 4), hasAudio: true)
        p.media = [media]
        let clip = try p.insert(media: media.id, inTrack: p.audioTracks[0].id, at: .zero)
        let cut = try p.split(clip.id, at: Time(seconds: 2))
        let word = TranscriptWord(text: "secret", start: Time(seconds: 1.8), duration: Time(seconds: 0.4))
        let files = [media.id: Transcript(mediaID: media.id, locale: "en", words: [word])]
        var review = CensorReview(hits: p.censorHits(files, cleanup: rules))
        review.checkCoverage(in: p, files: files, rules: rules, sourceStreams: [:])
        let left = try XCTUnwrap(review.scoped(to: cut.left).hits.first)
        let right = try XCTUnwrap(review.scoped(to: cut.right).hits.first)
        XCTAssertTrue(review.gaps.isEmpty)
        XCTAssertEqual(review.labels[left.id], "\(p.audioTracks[0].name) · Word start")
        XCTAssertEqual(review.labels[right.id], "\(p.audioTracks[0].name) · Word end")
        let choices = [left.id: WordCensor.Sound.mute, right.id: .bleep]
        XCTAssertEqual(review.scoped(to: cut.right).actions([left.id: .mute]), [:])
        let selected = review.scoped(to: cut.left).actions(choices)
        XCTAssertEqual(selected, [left.id: .mute])
        XCTAssertEqual(review.scoped(to: nil).actions(choices), choices)
        try p.autoCensor(files, choices: selected, cleanup: rules, pitch: 880, level: 1)
        XCTAssertEqual(p.clip(cut.left)?.censors?.first?.sound, .mute)
        XCTAssertNil(p.clip(cut.right)?.censors)
    }

    func testEveryFragmentHasAnActionOrAnExplicitGapNeverBoth() throws {
        var p = Project(name: "Split word")
        p.settings.frameRate = .fps60
        let media = MediaItem(name: "Mic", kind: .audio, fileName: "mic.wav", duration: Time(seconds: 4), hasAudio: true)
        p.media = [media]
        let clip = try p.insert(media: media.id, inTrack: p.audioTracks[0].id, at: .zero)
        let cut = try p.split(clip.id, at: Time(seconds: 1.95))
        _ = try p.split(cut.right, at: Time(seconds: 2.05))
        let word = TranscriptWord(text: "secret", start: Time(seconds: 1.8), duration: Time(seconds: 0.4))
        let files = [media.id: Transcript(mediaID: media.id, locale: "en", words: [word])]
        var review = CensorReview(hits: p.censorHits(files, cleanup: rules))
        review.checkCoverage(in: p, files: files, rules: rules, sourceStreams: [:])
        for piece in p.audioTracks[0].clips {
            let selected = review.scoped(to: piece.id)
            XCTAssertEqual(selected.hits.count + selected.gaps.count, 1)
            if let gap = selected.gaps.first {
                XCTAssertEqual(gap.start, max(word.start, piece.start))
                XCTAssertEqual(gap.end, min(word.end, piece.end))
            }
        }
    }

    func testOnlyWarnForMissingUnprotectedAudibleFragmentsInScope() throws {
        var original = Project(name: "Recording")
        var media = MediaItem(name: "Recording", kind: .audio, fileName: "mic.mov", duration: Time(seconds: 4), hasAudio: true)
        media.audioStreams = [MediaAudioStream(index: 0, name: "Game"), MediaAudioStream(index: 1, name: "Mic")]
        original.media = [media]
        let clip = try original.insert(media: media.id, inTrack: original.audioTracks[0].id, at: .zero, streams: .merged)
        let words = [1.8, 2.0].map { TranscriptWord(text: "secret", start: Time(seconds: $0), duration: Time(seconds: 0.4)) }
        // The second word starts exactly at the cut. It does not touch the left clip.
        let files = [media.id: Transcript(mediaID: media.id, locale: "en", words: words)]
        let mic = [media.id: [1]]
        func check(_ p: Project, _ routes: [UUID: [Int]]) -> CensorReview {
            // Simulate an engine returning only the portions on the right.
            let matches = p.censorHits(files, cleanup: rules, sourceStreams: routes).filter { $0.clipID != clip.id }
            var result = CensorReview(hits: matches)
            result.checkCoverage(in: p, files: files, rules: rules, sourceStreams: routes)
            return result
        }
        for route in [nil, 0, 1] as [Int?] {
            var p = original
            if let route {
                let streams = [media.id: [route]]
                let hit = try XCTUnwrap(p.censorHits(files, cleanup: rules, sourceStreams: streams).first)
                try p.autoCensor(files, choices: [hit.id: .mute], cleanup: rules, pitch: 880, level: 1, sourceStreams: streams)
            }
            let cut = try p.split(clip.id, at: Time(seconds: 2))
            // Trim the start to make only the final 100 ms of the first half audible.
            _ = try p.trimStart(cut.left, to: Time(seconds: 1.9))
            let review = check(p, mic)
            XCTAssertTrue(review.scoped(to: cut.right).gaps.isEmpty)
            XCTAssertEqual(review.scoped(to: cut.left).gaps.map(\.start), route == 1 ? [] : [Time(seconds: 1.9)])
            XCTAssertTrue(check(p, [media.id: [9]]).gaps.isEmpty)
            try p.setTrackMuted(p.audioTracks[0].id, true)
            XCTAssertTrue(check(p, mic).gaps.isEmpty)
        }
    }

    func testWholeSegmentGetsOneReviewOrWarningAcrossCoreVersions() throws {
        var p = Project(name: "Segment")
        let mic = MediaItem(name: "Mic", kind: .audio, fileName: "mic.wav", duration: Time(seconds: 2), hasAudio: true)
        p.media = [mic]
        _ = try p.insert(media: mic.id, inTrack: p.audioTracks[0].id, at: .zero)
        let word = TranscriptWord(text: "my secret!", start: Time(seconds: 0.8), duration: Time(seconds: 0.2))
        let files = [mic.id: Transcript(mediaID: mic.id, locale: "en", words: [word])]
        var review = CensorReview(hits: p.censorHits(files, cleanup: rules))
        review.checkCoverage(in: p, files: files, rules: rules, sourceStreams: [:])
        XCTAssertEqual(review.hits.count + review.gaps.count, 1)
        XCTAssertTrue(review.actions([:]).isEmpty)
    }

    func testMissingSegmentWarnsOnceAndOnlyForSelectedTerms() throws {
        var p = Project(name: "Phrases")
        let mic = MediaItem(name: "Mic", kind: .audio, fileName: "mic.wav", duration: Time(seconds: 4), hasAudio: true)
        p.media = [mic]
        let clip = try p.insert(media: mic.id, inTrack: p.audioTracks[0].id, at: .zero)
        func review(_ text: String, extra: [String] = ["secret"], allowed: [String] = [],
                    include: Bool = false) -> CensorReview {
            let word = TranscriptWord(text: text, start: Time(seconds: 1), duration: Time(seconds: 0.4))
            let files = [mic.id: Transcript(mediaID: mic.id, locale: "en", words: [word, word])]
            // Exercise a missing result independently of the installed Core.
            // A returned hit must not turn into a warning when the user skips it.
            let hits = include ? p.timelineWords(files) : []
            var result = CensorReview(hits: hits)
            result.checkCoverage(in: p, files: files,
                                 rules: CaptionCleanup(profanity: .off, extraProfanity: extra, allowedWords: allowed),
                                 sourceStreams: [:])
            return result
        }
        let uncovered = review("my SÉCRET! secret")
        XCTAssertEqual(uncovered.gaps.count, 1)
        XCTAssertEqual(uncovered.gaps.first?.start, Time(seconds: 1))
        XCTAssertEqual(uncovered.gaps.first?.end, Time(seconds: 1.4))
        XCTAssertTrue(uncovered.scoped(to: UUID()).gaps.isEmpty)
        XCTAssertEqual(uncovered.scoped(to: clip.id).gaps.count, 1)
        XCTAssertTrue(uncovered.actions([:]).isEmpty)
        XCTAssertTrue(review("my secret!", allowed: ["SECRET"]).gaps.isEmpty)
        XCTAssertTrue(review("my secret!", allowed: ["my secret"]).gaps.isEmpty)
        XCTAssertTrue(review("a secretary").gaps.isEmpty)
        XCTAssertEqual(review("a secretary", extra: ["secr*"]).gaps.count, 1)
        XCTAssertEqual(review("a top-secret document", extra: ["*secret*"]).gaps.count, 1)
        XCTAssertEqual(review("our secret code today", extra: ["secret code"]).gaps.count, 1)
        XCTAssertTrue(review("our secret code today", extra: ["secret code"], allowed: ["secret code"]).gaps.isEmpty)
        XCTAssertEqual(review("our secret code today", extra: ["secret code"], allowed: ["code"]).gaps.count, 1)
        XCTAssertTrue(review("our secret postal code", extra: ["secret code"]).gaps.isEmpty)
        let found = review("my secret!", include: true)
        XCTAssertTrue(found.actions([:]).isEmpty)
        XCTAssertTrue(found.gaps.isEmpty)
        XCTAssertTrue(found.labels.isEmpty)
    }

    func testBatchWarningsKeepTimeForEveryOccurrenceAndRespectExceptions() throws {
        var p = Project(name: "Batch review")
        let mic = MediaItem(name: "Mic", kind: .audio, fileName: "mic.wav", duration: Time(seconds: 8), hasAudio: true)
        p.media = [mic]
        _ = try p.insert(media: mic.id, inTrack: p.audioTracks[0].id, at: .zero)
        let words = ["my SECRET!", "our code", "your secret", "my secret code", "their code", "my document"]
            .enumerated().map {
                TranscriptWord(text: $1, start: Time(seconds: Double($0)), duration: Time(seconds: 0.4))
            }
        let files = [mic.id: Transcript(mediaID: mic.id, locale: "en", words: words)]
        var result = CensorReview()
        let terms = ["secret", "code", "secret code"]
        for (allowed, expected) in [([], [0, 1, 2, 3, 4]), (["your secret", "code"], [0, 3]),
                                    (["code", "secret"], [])] {
            result.checkCoverage(in: p, files: files,
                                 rules: CaptionCleanup(profanity: .off, extraProfanity: terms, allowedWords: allowed),
                                 sourceStreams: [:])
            XCTAssertEqual(result.gaps.map(\.start), expected.map { Time(seconds: Double($0)) })
        }
    }

    func testOneReviewCoversOnlyIdenticalSourceSegmentsInThatClip() throws {
        var p = Project(name: "Repeated source")
        let mic = MediaItem(name: "Mic", kind: .audio, fileName: "mic.wav", duration: Time(seconds: 4), hasAudio: true)
        p.media = [mic]
        let first = try p.insert(media: mic.id, inTrack: p.audioTracks[0].id, at: .zero)
        let repeatClip = try p.insert(media: mic.id, inTrack: p.audioTracks[0].id, at: Time(seconds: 4))
        try p.setReversed(repeatClip.id, true)
        let word = TranscriptWord(text: "my secret!", start: Time(seconds: 1), duration: Time(seconds: 0.4))
        var files = [mic.id: Transcript(mediaID: mic.id, locale: "en", words: [word, word])]
        // Stand in for an engine that returns one actionable row per exact duplicate.
        let hit = try XCTUnwrap(p.timelineWords(files).first { $0.clipID == first.id && $0.index == 0 })
        var result = CensorReview(hits: [hit])
        result.checkCoverage(in: p, files: files, rules: rules, sourceStreams: [:])
        XCTAssertEqual(result.gaps.map(\.clipID), [repeatClip.id])
        XCTAssertEqual(result.gaps.first?.start, Time(seconds: 6.6))
        XCTAssertTrue(result.actions([:]).isEmpty)
        files[mic.id]?.words[1].text = "also secret!"
        result.checkCoverage(in: p, files: files, rules: rules, sourceStreams: [:])
        XCTAssertEqual(result.gaps.map(\.clipID), [first.id, repeatClip.id])
        files[mic.id]?.words[1].text = word.text
        files[mic.id]?.words[1].duration = Time(seconds: 0.5)
        result.checkCoverage(in: p, files: files, rules: rules, sourceStreams: [:])
        XCTAssertEqual(result.scoped(to: first.id).gaps.first?.end, Time(seconds: 1.5))
    }

    func testCorrectedPhrasesRefreshCoverageWithoutChangingExistingAudio() throws {
        var p = Project(name: "Corrections")
        let mic = MediaItem(name: "Mic", kind: .audio, fileName: "mic.wav", duration: Time(seconds: 4), hasAudio: true)
        p.media = [mic]
        _ = try p.insert(media: mic.id, inTrack: p.audioTracks[0].id, at: .zero)
        let word = TranscriptWord(text: "secret", start: Time(seconds: 1), duration: Time(seconds: 0.4))
        var files = [mic.id: Transcript(mediaID: mic.id, locale: "en", words: [word])]
        let hit = try XCTUnwrap(p.censorHits(files, cleanup: rules).first)
        try p.autoCensor(files, choices: [hit.id: .mute], cleanup: rules, pitch: 880, level: 0.5)
        let protected = p
        var result = CensorReview()
        files[mic.id]?.words[0].text = "my secret!"
        result.checkCoverage(in: p, files: files, rules: rules, sourceStreams: [:])
        XCTAssertTrue(result.gaps.isEmpty)
        files[mic.id]?.words[0].start = Time(seconds: 1.1)
        result.checkCoverage(in: p, files: files, rules: rules, sourceStreams: [:])
        XCTAssertEqual(result.gaps.count, 1)
        files[mic.id]?.words[0].text = "my correction"
        result.checkCoverage(in: p, files: files, rules: rules, sourceStreams: [:])
        XCTAssertTrue(result.gaps.isEmpty)
        XCTAssertEqual(p, protected)
    }
}
