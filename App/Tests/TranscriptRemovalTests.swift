import EditorCore
import XCTest
@testable import Editor

final class TranscriptRemovalTests: XCTestCase {
    func testPhraseSearchRepeatsWithoutDoublingSeparatedStreams() throws {
        var p = Project(name: "Gameplay", settings: ProjectSettings(frameRate: .ntsc30))
        var file = MediaItem(name: "OBS", kind: .audio, fileName: "obs.m4a", duration: Time(seconds: 8), hasAudio: true)
        file.audioStreams = [MediaAudioStream(index: 0, name: "Game"), MediaAudioStream(index: 1, name: "Mic")]
        p.media.append(file)
        let a = try XCTUnwrap(p.tracks.firstIndex(where: { $0.kind == .audio }))
        let b = p.addTrack(.audio)
        let other = try XCTUnwrap(p.tracks.firstIndex(where: { $0.id == b }))
        let duration = FrameRate.ntsc30.time(ofFrame: 60)
        var game = Clip(mediaID: file.id, start: .zero, duration: duration)
        game.audioStream = 0
        var mic = Clip(mediaID: file.id, start: .zero, duration: duration)
        mic.audioStream = 1
        let repeated = Clip(mediaID: file.id, start: duration, duration: duration)
        p.tracks[a].clips = [game, repeated]
        p.tracks[other].clips = [mic]
        let words = [TranscriptWord(text: "Héllo,", start: Time(seconds: 0.1), duration: Time(seconds: 0.2)),
                     TranscriptWord(text: "world!", start: Time(seconds: 0.4), duration: Time(seconds: 0.2))]
        let files = [file.id: Transcript(mediaID: file.id, locale: "en", words: words)]
        let spoken = TimelineSpeech.words(p, files: files)
        XCTAssertEqual(spoken.map(\.text), ["Héllo,", "world!", "Héllo,", "world!"])
        let query = "hello WORLD"
        let found = TranscriptSearch.matches(query, in: spoken.map(\.text))
        let review = TranscriptRemoval(project: p, path: [], files: files, words: spoken, selections: found,
                                       query: query, ripple: true)
        let rows = review.matches()
        XCTAssertEqual(rows.map(\.id), [0, 2])
        let second = try XCTUnwrap(rows.last)
        let cuts = review.cuts(rows, selected: [second.id])
        XCTAssertEqual(cuts, [second.span])
        XCTAssertEqual(cuts.first?.start, FrameRate.ntsc30.floor(duration + Time(seconds: 0.1)))
        XCTAssertTrue(review.cuts(rows, selected: []).isEmpty)
        XCTAssertFalse(review.isCurrent(project: p, path: [UUID()], files: files))
        var edited = files
        edited[file.id]?.words[0].text = "Changed"
        XCTAssertFalse(review.isCurrent(project: p, path: [], files: edited))
        var lift = p
        try lift.lift(ranges: cuts)
        XCTAssertEqual(lift.duration, p.duration)
        try p.extract(ranges: cuts)
        XCTAssertEqual(p.duration, duration + duration - second.span.duration)
        XCTAssertFalse(review.isCurrent(project: p, path: [], files: files))
    }
}
