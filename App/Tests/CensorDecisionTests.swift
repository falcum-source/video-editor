import EditorCore
import XCTest
@testable import Editor

final class CensorDecisionTests: XCTestCase {
    private let rules = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])

    private func review(_ p: Project, _ files: [UUID: Transcript], _ streams: [UUID: [Int]]) -> CensorReview {
        var result = CensorReview(hits: p.censorHits(files, cleanup: rules, sourceStreams: streams),
                                  previous: p.previousCensors(files, cleanup: rules, sourceStreams: streams))
        result.checkCoverage(in: p, files: files, rules: rules, sourceStreams: streams)
        return result
    }

    func testAddingAMicrophoneNeverAutomaticallyReplacesAnExistingMute() throws {
        var p = Project(name: "Two mics")
        var item = MediaItem(name: "Recording", kind: .audio, fileName: "two.m4a", duration: Time(seconds: 4), hasAudio: true)
        item.audioStreams = [MediaAudioStream(index: 0, name: "Room"), MediaAudioStream(index: 1, name: "Mic")]
        p.media = [item]
        let track = p.audioTracks[0]
        let clip = try p.insert(media: item.id, inTrack: track.id, at: .zero, streams: .merged)
        let other = try p.insert(media: item.id, inTrack: track.id, at: item.duration, streams: .merged)
        let word = TranscriptWord(text: "secret", start: Time(seconds: 1), duration: Time(seconds: 0.5))
        let files = [item.id: Transcript(mediaID: item.id, locale: "en", words: [word])]
        let first = [item.id: [1]], both = [item.id: [0, 1]]
        let before = review(p, files, first)
        let hit = try XCTUnwrap(before.hits.first)
        try p.autoCensor(files, choices: [hit.id: .mute], cleanup: rules, pitch: 440, level: 1, sourceStreams: first)
        let muted = try XCTUnwrap(p.clip(clip.id)?.censors)
        let one = review(p, files, first)
        let initial = one.refreshed(from: CensorReview(), keeping: .init())
        XCTAssertEqual(one.routes[hit.id]?.existing, "Mute")
        XCTAssertNil(initial.choices[hit.id])
        XCTAssertFalse(one.needsDecision(initial))

        let expanded = review(p, files, both)
        XCTAssertTrue(expanded.previous.isEmpty)
        var next = expanded.refreshed(from: one, keeping: initial)
        XCTAssertEqual(expanded.routes[hit.id]?.label(), "\(track.name) · Streams 1, 2")
        XCTAssertTrue(expanded.routes[hit.id]?.warning?.contains("Mute on 2 only") == true)
        XCTAssertTrue(expanded.needsDecision(next))
        XCTAssertTrue(expanded.scoped(to: clip.id).needsDecision(next))
        XCTAssertFalse(expanded.scoped(to: other.id).needsDecision(next))
        XCTAssertNil(next.choices[hit.id])
        next.choose(nil, for: hit.id)
        let keep = expanded.refreshed(from: expanded, keeping: next)
        XCTAssertFalse(expanded.needsDecision(keep))
        var preserving = p
        try preserving.autoCensor(files, choices: keep.choices, cleanup: rules, pitch: 880, level: 0.2, sourceStreams: both)
        XCTAssertEqual(preserving.clip(clip.id)?.censors, muted)
        XCTAssertEqual(preserving.clip(other.id)?.censors?.map(\.sound), [.bleep, .bleep])

        next.choose(.mute, for: hit.id)
        let apply = expanded.scoped(to: clip.id).actions(next.choices)
        try p.autoCensor(files, choices: apply, cleanup: rules, pitch: 880, level: 0.2, sourceStreams: both)
        XCTAssertEqual(p.clip(clip.id)?.censors?.map(\.sound), [.mute, .mute])
        XCTAssertNil(p.clip(other.id)?.censors)
        let finished = review(p, files, both)
        XCTAssertNil(finished.refreshed(from: expanded, keeping: next).choices[hit.id])
    }

    func testSameTimelineWordAtAnotherSourceTimeCannotInheritAChosenSound() throws {
        var p = Project(name: "Slip")
        let item = MediaItem(name: "Mic", kind: .audio, fileName: "voice.wav", duration: Time(seconds: 5), hasAudio: true)
        p.media = [item]
        let clip = Clip(mediaID: item.id, start: .zero, duration: Time(seconds: 3))
        p.tracks = [Track(kind: .audio, name: "Voice", clips: [clip])]
        let word = TranscriptWord(text: "secret", start: Time(seconds: 1), duration: Time(seconds: 0.4), speaker: 0)
        var files = [item.id: Transcript(mediaID: item.id, locale: "en", words: [word])]
        let original = review(p, files, [:])
        let hit = try XCTUnwrap(original.hits.first)
        var choice = original.refreshed(from: .init(), keeping: .init())
        choice.choose(.custom, for: hit.id)
        files[item.id]?.words[0].speaker = 1
        let renamed = review(p, files, [:])
        XCTAssertEqual(renamed.refreshed(from: original, keeping: choice).choices[hit.id], .custom)
        p.tracks[0].clips[0].sourceStart = Time(seconds: 1)
        files[item.id]?.words[0].start = Time(seconds: 2)
        let slipped = review(p, files, [:])
        XCTAssertEqual(slipped.hits.first?.range, hit.range)
        XCTAssertEqual(slipped.refreshed(from: original, keeping: choice).choices[hit.id], .bleep)
    }
}
