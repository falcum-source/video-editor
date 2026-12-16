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
        review.checkCuts(in: p, files: files, rules: rules, sourceStreams: [:])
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
        review.checkCuts(in: p, files: files, rules: rules, sourceStreams: [:])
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
            result.checkCuts(in: p, files: files, rules: rules, sourceStreams: routes)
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
}
