import EditorCore
import XCTest
@testable import Editor

final class DuckingInputTests: XCTestCase {
    private func session() -> Project {
        var p = Project(name: "Dialogue and music")
        let length = Time(seconds: 8)
        var take = MediaItem(name: "Session", kind: .audio, fileName: "session.mov", duration: length, hasAudio: true)
        take.audioStreams = [MediaAudioStream(index: 0, name: "Game"), MediaAudioStream(index: 1, name: "Mic")]
        let song = MediaItem(name: "Song", kind: .audio, fileName: "song.wav", duration: length, hasAudio: true)
        p.media = [take, song]
        for stream in [0, 1, 0, Clip.allAudioStreams] {
            let start = p.tracks[1].end
            var cut = Clip(mediaID: take.id, start: start, duration: Time(seconds: 2), sourceStart: start)
            cut.audioStream = stream
            p.tracks[1].clips.append(cut)
        }
        let music = Clip(mediaID: song.id, start: .zero, duration: length)
        p.tracks.append(Track(kind: .audio, name: "Song", clips: [music]))
        return p
    }

    private func wave(_ streams: [Int]) -> Waveform {
        var builder = WaveformBuilder(sampleRate: 100, channels: 1, samplesPerPeak: 1)
        // The microphone alone carries speech in every two-second section.
        let samples: [Float] = (0..<800).map { streams.contains(1) && (50..<100).contains($0 % 200) ? 0.6 : 0 }
        builder.append(samples)
        return builder.finish()
    }

    func testListenOnlyToTheStreamsEachCutPlays() throws {
        var p = session()
        let d = p.tracks[1].id, m = p.tracks[2].id
        let input = try DuckingInput(p, dialogue: d, music: m)
        XCTAssertEqual(input.routes.count, 3, "Repeated stream choices share one read")
        var waves: [UUID: Waveform] = [:]
        for (route, key) in input.routes { waves[key] = wave(route.streams) }
        let song = try XCTUnwrap(input.duck(waves, settings: DuckingSettings())?.clips.first)
        XCTAssertEqual(song.mediaID, p.media[1].id)
        let old = try p.autoDuck(dialogueTrack: d, musicTrack: m, waveforms: [p.media[0].id: wave([0, 1])])
        XCTAssertEqual(old.count, 4, "The old merged waveform falsely detects two extra words")
        for time in [0.75, 4.75] {
            XCTAssertEqual(song.volume(at: Time(seconds: time)), 1, accuracy: 0.001)
        }
        for time in [2.75, 6.75] {
            XCTAssertEqual(song.volume(at: Time(seconds: time)), DuckingSettings().duckedGain, accuracy: 0.001)
        }
    }

    func testMissingMutedLockedDisabledAndSoloTracks() throws {
        var p = session()
        let d = p.tracks[1].id, m = p.tracks[2].id
        let input = try DuckingInput(p, dialogue: d, music: m)
        XCTAssertThrowsError(try input.duck([:], settings: DuckingSettings())) {
            XCTAssertEqual($0 as? EditError, .noSound)
        }
        p.tracks[1].clips[1].isEnabled = false
        p.tracks[1].clips[3].muted = true
        let remaining = try DuckingInput(p, dialogue: d, music: m)
        XCTAssertEqual(remaining.routes.keys.map(\.streams), [[0]])
        let key = try XCTUnwrap(remaining.routes.values.first)
        XCTAssertNil(try remaining.duck([key: wave([0])], settings: DuckingSettings()))
        p.tracks[2].solo = true
        XCTAssertTrue(try DuckingInput(p, dialogue: d, music: m).routes.isEmpty)
        p.tracks[2].locked = true
        XCTAssertThrowsError(try DuckingInput(p, dialogue: d, music: m)) {
            XCTAssertEqual($0 as? EditError, .trackLocked)
        }
    }
}
