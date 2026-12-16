import EditorCore
import XCTest
@testable import Editor

final class ReverseSpeechTests: XCTestCase {
    private func t(_ seconds: Double) -> Time { Time(seconds: seconds) }

    private func fixture(backwards: Bool, treatment: WordCensor.Sound = .reverse) throws -> (Project, UUID) {
        var p = Project(name: "Direction")
        var mic = MediaItem(name: "Mic", kind: .audio, fileName: "voice.mov", duration: t(2), hasAudio: true)
        mic.audioStreams = [MediaAudioStream(index: 0, name: "Game"), MediaAudioStream(index: 1, name: "Mic")]
        p.media = [mic]
        let id = try p.insert(media: mic.id, inTrack: p.audioTracks[0].id, at: .zero, streams: .merged).id
        try p.setReversed(id, backwards)
        let word = TranscriptWord(text: "secret", start: t(0.75), duration: t(0.5))
        let files = [mic.id: Transcript(mediaID: mic.id, locale: "en", words: [word])]
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let routes = [mic.id: [1]]
        let hit = try XCTUnwrap(p.censorHits(files, cleanup: cleanup, sourceStreams: routes).first)
        // The same two-tone source in both cases. As in the editor, Reverse
        // undoes backwards speech when the clip is already playing backwards.
        let source = (0..<12_000).map { i in
            Float(0.5 * sin(2 * Double.pi * (i < 6_000 ? 440.0 : 880.0) * Double(i) / WordCensor.rate))
        }
        let pcm = WordCensor.encode(source, reverse: treatment == .reverse && !backwards)
        try p.autoCensor(files, choices: [hit.id: treatment], cleanup: cleanup, pitch: 880, level: 1,
                         replacements: treatment == .reverse ? [hit.id: [1: pcm]] : [:], sourceStreams: routes)
        return (p, id)
    }

    func testChangingDirectionNeverChangesSavedSpeechOrItsWarning() throws {
        for applyingBackwards in [false, true] {
            var (project, id) = try fixture(backwards: applyingBackwards)
            for nowBackwards in [false, true] {
                try project.setReversed(id, nowBackwards)
                let reopened = try ProjectFile.decode(ProjectFile.encode(project))
                let clip = try XCTUnwrap(reopened.clip(id))
                XCTAssertEqual(ReverseSpeech.first(in: reopened), t(0.75))
                var lane = AudioLaneProgram()
                lane.add(clip, stream: 1)
                let renderer = AudioLaneRenderer(lane, format: AudioFormat(sampleRate: 48_000, channels: 1, maxFrames: 4_800))
                for start in [0.8, 1.1] {
                    var samples = [Float](repeating: 0, count: 4_800)
                    samples.withUnsafeMutableBufferPointer {
                        renderer.render([$0.baseAddress!], count: 1, frames: 4_800, start: t(start),
                                        flicksPerSample: Double(Time.perSecond) / 48_000)
                    }
                    let cycles = zip(samples, samples.dropFirst()).filter { $0.0 < 0 && $0.1 >= 0 }.count
                    XCTAssertEqual(Double(cycles * 10), applyingBackwards == (start < 1) ? 440 : 880, accuracy: 10)
                }
            }
        }
    }

    func testSelectedMicRangeAndNestedQueueSnapshotSurviveClipboardRoundTrip() throws {
        var (p, id) = try fixture(backwards: true)
        XCTAssertNil(ReverseSpeech.first(in: p, audio: false))
        XCTAssertNil(ReverseSpeech.first(in: p, range: .range(TimeRange(start: .zero, end: t(0.4)))))
        try p.setAudioStream(id, to: 0)
        XCTAssertNil(ReverseSpeech.first(in: p))
        try p.setAudioStream(id, to: 1)
        let compound = try p.nest(clipIDs: [id], name: "Interview")
        let copied = try ClipClipboard.decode(p.copy(clips: [compound]).encoded())
        XCTAssertTrue(ReverseSpeech.embedded(in: copied))
        let queued = try ExportQueueItem(project: p, settings: ExportSettings(), title: "Mix")
        let snapshot = try XCTUnwrap(queued.snapshot)
        XCTAssertEqual(ReverseSpeech.first(in: snapshot), t(0.75))
        let (clean, otherID) = try fixture(backwards: true, treatment: .mute)
        XCTAssertNil(ReverseSpeech.first(in: clean))
        XCTAssertFalse(ReverseSpeech.embedded(in: try clean.copy(clips: [otherID])))
    }

    func testDelayCanCarryTheSavedWordIntoAFollowingRange() throws {
        let (p, id) = try fixture(backwards: true)
        let at = try XCTUnwrap(p.locate(id))
        let range = ExportRange.range(TimeRange(start: t(1.3), end: t(1.4)))
        XCTAssertNil(ReverseSpeech.first(in: p, range: range))
        var echo = AudioEffect(kind: .delay)
        echo.parameters["time"] = Animatable(value: 200)
        echo.parameters["mix"] = Animatable(value: 1)
        echo.parameters["feedback"] = Animatable(value: 0)
        for onStrip in [false, true] {
            var mix = p
            let track = p.tracks[at.track].id
            if onStrip {
                let added = try mix.addMixEffect(.delay, to: .track(track))
                for (key, value) in echo.parameters {
                    try mix.setMixEffectParameter(key, of: added.id, in: .track(track), to: value.value, at: nil)
                }
            } else {
                mix.tracks[at.track].clips[at.clip].audioEffects = [echo]
            }
            XCTAssertEqual(ReverseSpeech.first(in: mix, range: range), t(0.75))
            var lane = AudioLaneProgram()
            lane.add(try XCTUnwrap(mix.clip(id)), stream: 1)
            let paths = AudioPath.plan(mix.mixPaths(for: mix.tracks[at.track]), track: mix.tracks[at.track], metered: false)
            lane.stages = try XCTUnwrap(paths.first).stages(meters: nil)
            let renderer = AudioLaneRenderer(lane, format: AudioFormat(sampleRate: 48_000, channels: 1, maxFrames: 512))
            var samples = [Float](repeating: 0, count: 24_000)
            samples.withUnsafeMutableBufferPointer { buffer in
                for i in stride(from: 0, to: buffer.count, by: 257) {
                    renderer.render([buffer.baseAddress! + i], count: 1, frames: min(257, buffer.count - i),
                                    start: t(1 + Double(i) / 48_000), flicksPerSample: Double(Time.perSecond) / 48_000)
                }
            }
            XCTAssertGreaterThan(samples[14_400..<19_200].max() ?? 0, 0.45)
            mix.tracks[at.track].clips[at.clip].muted = true
            XCTAssertNil(ReverseSpeech.first(in: mix))
        }
    }
}
