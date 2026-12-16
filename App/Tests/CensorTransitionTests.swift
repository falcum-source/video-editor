import EditorCore
import XCTest
@testable import Editor

final class CensorTransitionTests: XCTestCase {
    private func seconds(_ value: Double) -> Time { Time(seconds: value) }

    func testBleepCoversPlayedHandlesAndOnlyReviewedCaptionsAreStarred() throws {
        var project = Project(name: "Crossfade")
        let item = MediaItem(name: "Interview", kind: .audio, fileName: "mic.wav", duration: seconds(5), hasAudio: true)
        project.media = [item]
        let clip = Clip(mediaID: item.id, start: seconds(1), duration: seconds(2), sourceStart: seconds(1))
        let audio = try XCTUnwrap(project.tracks.firstIndex { $0.kind == .audio })
        project.tracks[audio].clips = [clip]
        let words = [0.8, 1.7, 2.6].map { TranscriptWord(text: "secret", start: seconds($0), duration: seconds(0.6)) }
        let files = [item.id: Transcript(mediaID: item.id, locale: "en", words: words)]
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let hits = project.censorHits(files, cleanup: cleanup, clipID: clip.id)
        XCTAssertEqual(hits.count, 3)
        guard hits.count == 3 else { return }
        let first = hits[0], last = hits[2]
        let line = TimedCaption(text: "secret secret secret", range: clip.range, words: Project.captionWords(hits))
        let track = try project.addCaptions(timed: [line])
        try project.autoCensor(files, choices: [first.id: .bleep, last.id: .bleep],
                               cleanup: cleanup, pitch: 880, level: 0.2)
        XCTAssertEqual(project.track(track)?.clips.first?.title?.text, "s***** secret s*****")
        var edited = try XCTUnwrap(project.clip(clip.id))
        for reversed in [false, true] {
            edited.reversed = reversed
            var plain = AudioLaneProgram()
            plain.add(edited)
            XCTAssertEqual(plain.pieces.first?.censors.map(\.range), [first.range, last.range])
            var overlap = AudioLaneProgram()
            overlap.add(edited, before: seconds(0.1), after: seconds(0.4))
            let edits = try XCTUnwrap(overlap.pieces.first?.censors)
            XCTAssertEqual(edits.map(\.range), [TimeRange(start: seconds(0.9), end: seconds(1.4)),
                                                 TimeRange(start: seconds(2.6), end: seconds(3.2))])
            XCTAssertEqual(edits.first?.edit.source, reversed ? words[2].range : words[0].range)
            XCTAssertEqual(edits.map(\.edit.sound), [.bleep, .bleep])
        }
    }
}
