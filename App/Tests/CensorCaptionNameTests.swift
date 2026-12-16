import EditorCore
import XCTest
@testable import Editor

final class CensorCaptionNameTests: XCTestCase {
    func testAutoCensorMasksOnlyGeneratedTitleNamesAndUndoesTogether() throws {
        var p = Project(name: "Interview")
        let item = MediaItem(name: "Mic", kind: .audio, fileName: "mic.wav", duration: Time(seconds: 4), hasAudio: true)
        p.media = [item]
        _ = try p.insert(media: item.id, inTrack: p.audioTracks[0].id, at: .zero)
        let words = [0.2, 1.2, 2.2].map {
            TranscriptWord(text: "secret!", start: Time(seconds: $0), duration: Time(seconds: 0.3))
        }
        let files = [item.id: Transcript(mediaID: item.id, locale: "en", words: words)]
        let rules = CaptionCleanup(profanity: .hide, extraProfanity: ["secret"])
        let hits = p.censorHits(files, cleanup: rules)
        let captions = hits.map {
            TimedCaption(text: "secret!\nagain", range: $0.range, words: Project.wordsByLength("secret! again", over: $0.range))
        }
        let trackID = try p.addCaptions(timed: captions)
        let index = try XCTUnwrap(p.tracks.firstIndex { $0.id == trackID })
        let cues = p.tracks[index].clips
        guard cues.count == 3 else { return XCTFail("Expected three titles") }
        let renamed = try XCTUnwrap(p.media.firstIndex { $0.id == cues[1].mediaID })
        p.media[renamed].name = "Custom title"
        p.tracks[index].clips[0].name = "Take one"
        var history = History(p)
        let choices = Dictionary(uniqueKeysWithValues: hits.prefix(2).map { ($0.id, WordCensor.Sound.mute) })
        try history.perform("Auto censor") { next in
            try next.autoCensor(files, choices: choices, cleanup: rules, pitch: 880, level: 0.5)
            CensorReview.syncCaptionNames(from: p, to: &next)
        }
        let edited = history.project
        XCTAssertEqual(cues.map { edited.mediaItem($0.mediaID)?.name }, ["******!", "Custom title", "secret!"])
        XCTAssertEqual(edited.clip(cues[0].id)?.name, "Take one")
        XCTAssertEqual(edited.clip(cues[1].id)?.title?.text, "******!\nagain")
        XCTAssertEqual(edited.clip(cues[2].id)?.title?.text, "secret!\nagain")
        XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(edited)), edited)
        XCTAssertTrue(history.undo())
        XCTAssertEqual(history.project, p)
        XCTAssertTrue(history.redo())
        XCTAssertEqual(history.project, edited)
    }
}
