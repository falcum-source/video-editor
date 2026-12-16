import EditorCore
import XCTest
@testable import Editor

final class SilenceInputTests: XCTestCase {
    private func t(_ seconds: Double) -> Time { Time(seconds: seconds) }

    private func cuts() -> Project {
        var p = Project(name: "Split microphones")
        p.settings.frameRate = .fps60
        var item = MediaItem(name: "Replay", kind: .video, fileName: "game.mov", duration: t(8), hasAudio: true)
        item.audioStreams = [MediaAudioStream(index: 0, name: "Game"), MediaAudioStream(index: 1, name: "Mic")]
        p.media = [item]
        for stream in [0, 1, 0, Clip.allAudioStreams] {
            let start = p.tracks[1].end
            var clip = Clip(mediaID: item.id, start: start, duration: t(2), sourceStart: start)
            clip.audioStream = stream
            p.tracks[1].clips.append(clip)
        }
        return p
    }

    private func sound(_ active: (Int) -> Bool) -> Waveform {
        var builder = WaveformBuilder(sampleRate: 1000, channels: 1, samplesPerPeak: 1)
        builder.append((0..<8000).map { active($0) ? 1 : 0 })
        return builder.finish()
    }

    private func scan(_ input: SilenceInput) async throws -> [TimeRange] {
        for route in input.routes {
            let wave = sound { $0 / 2000 % 2 != route.stream }
            try await input.include(wave, for: route)
        }
        return try await input.pauses()
    }

    func testListenToEachCutAndReadEachStreamOnlyOnce() async throws {
        let p = cuts()
        let input = try SilenceInput(p, settings: SilenceSettings())
        XCTAssertEqual(input.routes.map(\.stream).sorted(), [0, 1])
        let union = try XCTUnwrap(Waveform.combined([sound { $0 / 2000 % 2 == 0 }, sound { $0 / 2000 % 2 == 1 }]))
        XCTAssertTrue(p.findSilences(waveforms: [p.media[0].id: union]).isEmpty)
        let pauses = try await scan(input)
        XCTAssertEqual(pauses, [TimeRange(start: .zero, end: t(5.9))])
        var done = p
        _ = try done.removeSilences(pauses)
        XCTAssertEqual(done.duration, t(2.1))
        XCTAssertEqual(done.tracks[1].clips.last?.audioStream, Clip.allAudioStreams)
        XCTAssertEqual(done.tracks[1].clips.last?.sourceStart, t(6))
    }

    func testReverseAndFastRampProtectThePlayedInterval() async throws {
        var p = cuts()
        var settings = SilenceSettings(minLength: t(0.1), padding: .zero, ignoreSoundsShorterThan: .zero)
        settings.step = t(0.1)
        for reverse in [true, false] {
            var clip = Clip(mediaID: p.media[0].id, start: .zero, duration: t(4))
            clip.reversed = reverse
            if !reverse {
                clip.speedRamp = [SpeedKey(time: .zero, speed: 4, easing: .hold), SpeedKey(time: t(1), speed: 1)]
            }
            p.tracks[1].clips = [clip]
            let input = try SilenceInput(p, settings: settings)
            let active = reverse ? 1000..<1200 : 2170..<2290
            let wave = sound { active.contains($0) }
            try await input.include(wave, for: XCTUnwrap(input.routes.first))
            let pauses = try await input.pauses()
            XCTAssertEqual(pauses, [TimeRange(start: .zero, end: t(reverse ? 2.8 : 0.5)),
                                    TimeRange(start: t(reverse ? 3 : 0.6), end: t(4))])
        }
    }

    func testOffsetLinkedAudioRetainsOrdinaryPeakAndPaddingRules() async throws {
        var p = cuts()
        let id = p.media[0].id, link = UUID()
        var picture = Clip(mediaID: id, start: .zero, duration: t(8))
        picture.linkID = link
        p.tracks[0].clips = [picture]
        var mic = Clip(mediaID: id, start: t(1), duration: t(4), sourceStart: t(1))
        mic.linkID = link
        mic.audioStream = 1
        p.tracks[1].clips = [mic]
        let input = try SilenceInput(p, settings: SilenceSettings())
        XCTAssertEqual(input.routes.map(\.stream), [1])
        let pauses = try await scan(input)
        let ordinary = p.findSilences(waveforms: [id: sound { $0 / 2000 % 2 == 0 }])
        XCTAssertEqual(pauses, ordinary)
        XCTAssertEqual(pauses, [TimeRange(start: .zero, end: t(0.9)), TimeRange(start: t(2.1), end: t(3.9)),
                                TimeRange(start: t(5.1), end: t(8))])
        p.tracks[1].muted = true
        XCTAssertTrue(try SilenceInput(p, settings: SilenceSettings()).routes.isEmpty)
    }

    func testLiveCrossfadeUsesTheOutgoingMicrophoneBeyondTheCut() async throws {
        var p = cuts()
        p.tracks[1].clips.removeLast(2)
        let incoming = p.tracks[1].clips[1].id
        try p.setTransition(incoming, Transition(kind: .crossDissolve, duration: t(1)))
        let input = try SilenceInput(p, settings: SilenceSettings())
        for route in input.routes {
            let wave = sound { route.stream == 0 && (2100..<2300).contains($0) }
            try await input.include(wave, for: route)
        }
        let pauses = try await input.pauses()
        XCTAssertEqual(pauses, [TimeRange(start: .zero, end: t(2)), TimeRange(start: t(2.4), end: t(4))])
    }

    func testMissingAndCancelledReadsNeverOfferAnIncompleteCutList() async throws {
        var p = cuts()
        let settings = SilenceSettings()
        let input = try SilenceInput(p, settings: settings)
        let first = try XCTUnwrap(input.routes.first)
        let quiet = sound { _ in false }
        do {
            try await input.include(quiet, for: first) { true }
            XCTFail("Cancelled read succeeded")
        } catch is CancellationError {}
        try await input.include(quiet, for: first)
        do {
            _ = try await input.pauses()
            XCTFail("An unread second mic must not count as a pause")
        } catch { XCTAssertEqual(error as? EditError, .noSound) }
        XCTAssertThrowsError(try SilenceInput(p, settings: settings) { _ in 1 })
        p.tracks[1].clips[1].muted = true
        p.tracks[1].clips[3].isEnabled = false
        XCTAssertEqual(try SilenceInput(p, settings: settings).routes.map(\.stream), [0])
        p.tracks[0].solo = true
        XCTAssertTrue(try SilenceInput(p, settings: settings).routes.isEmpty)
    }

    func testNestedHostSelectionMarksAndPreFaderSend() async throws {
        var p = cuts()
        let host = p.tracks[1].id
        _ = try p.nest(clipIDs: p.tracks[1].clips.map(\.id))
        let settings = SilenceSettings()
        let bounds = TimeRange(start: t(1), end: t(7))
        let input = try SilenceInput(p, settings: settings, tracks: [host], within: bounds)
        let pauses = try await scan(input)
        XCTAssertEqual(pauses, [TimeRange(start: t(1), end: t(5.9))])
        XCTAssertTrue(try SilenceInput(p, settings: settings, tracks: [p.tracks[0].id]).routes.isEmpty)
        p = cuts()
        let id = p.tracks[1].id
        let muted = p.addSubmix(), send = p.addSubmix()
        try p.setTrackOutput(id, to: muted.id)
        try p.setSubmixMuted(muted.id, true)
        p.tracks[1].volume = 0
        XCTAssertTrue(try SilenceInput(p, settings: settings).routes.isEmpty)
        try p.addSend(from: id, to: send.id, preFader: true)
        let heard = try await scan(SilenceInput(p, settings: settings))
        XCTAssertEqual(heard, [TimeRange(start: .zero, end: t(5.9))])
    }
}
