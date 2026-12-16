import EditorCore
import XCTest
@testable import Editor

final class HighlightSourceTests: XCTestCase {
    private func recording(_ names: [String]) -> MediaItem {
        var item = MediaItem(name: "Session", kind: .video, fileName: "a.mov", duration: Time(seconds: 120), hasAudio: true)
        item.audioStreams = names.enumerated().map { index, name in
            MediaAudioStream(index: index, trackID: 10 + index, channels: 2, name: name)
        }
        return item
    }

    func testMicFirstAndChatLastKeepGameAndVoiceSeparate() throws {
        let game = recording(["Host mic", "Game", "Discord"])
        let auto = try XCTUnwrap(HighlightRoute(item: game, count: 3, requested: nil))
        XCTAssertEqual(auto.action, 1)
        XCTAssertEqual(auto.separate, 0)
        XCTAssertEqual(HighlightRoute.automatic(game, count: 3, selected: 2), 2)
        XCTAssertEqual(HighlightRoute.automatic(game, count: 3, selected: 1, confirmed: [2]), 2)
        XCTAssertEqual(HighlightRoute(item: game, count: 3, requested: 1)?.voice, 1)
        XCTAssertNil(HighlightRoute(item: game, count: 3, requested: 4))
        let mixed = recording(["Game + mic", "Game", "Mic", "Discord"])
        let route = try XCTUnwrap(HighlightRoute(item: mixed, count: 4, requested: nil))
        XCTAssertEqual(route.action, 0)
        XCTAssertEqual(route.separate, 2)
        XCTAssertEqual(HighlightRoute.automatic(recording(["", "", ""]), count: 3), 2)
        XCTAssertEqual(HighlightRoute.automatic(recording(["", "", ""]), count: 3, selected: 1), 1)
    }

    func testCommentaryCanFollowChatOrACombinedFirstTrack() throws {
        let chat = recording(["Discord", "Music", "Game", "Headset mic", "Studio mic"])
        let route = try XCTUnwrap(HighlightRoute(item: chat, count: 5, requested: nil, confirmed: [4]))
        XCTAssertEqual(route.action, 2)
        XCTAssertEqual(route.separate, 4)
        let changed = try XCTUnwrap(HighlightRoute(item: chat, count: 5, requested: 3, confirmed: [4]))
        XCTAssertEqual(changed.action, 2)
        XCTAssertEqual(changed.separate, 3)
        let mixed = recording(["Game + Discord", "Game", "Mic"])
        XCTAssertEqual(HighlightRoute(item: mixed, count: 3, requested: 2)?.action, 0)
    }

    func testVoiceChangesReuseGameButNeverServeTheWrongMic() throws {
        let item = recording(["Game", "Host mic", "Guest mic"])
        let host = try XCTUnwrap(HighlightRoute(item: item, count: 3, requested: nil))
        let guest = try XCTUnwrap(HighlightRoute(item: item, count: 3, requested: 2))
        let mix = try XCTUnwrap(HighlightRoute(item: item, count: 3, requested: 0))
        let voice = HighlightAudioFeatures(loudness: [-30], pitch: [212], voiced: [1])
        var signals = HighlightSignals(mediaID: item.id, duration: item.duration,
                                       audio: HighlightAudioFeatures(loudness: [-12]), voice: voice, voiceStream: 2)
        XCTAssertTrue(HighlightSoundPlan(route: guest, cached: signals).matches)
        let change = HighlightSoundPlan(route: host, cached: signals)
        XCTAssertFalse(change.matches)
        XCTAssertFalse(change.readAction)
        XCTAssertTrue(change.readVoice)
        XCTAssertTrue(HighlightSoundPlan(route: mix, cached: signals).readAction)
        signals.audio = voice
        let back = HighlightSoundPlan(route: mix, cached: signals)
        XCTAssertFalse(back.readAction)
        XCTAssertFalse(back.readVoice)
        XCTAssertFalse(back.matches)
        signals.voice = nil
        signals.voiceStream = nil
        XCTAssertTrue(HighlightSoundPlan(route: mix, cached: signals).matches)
        XCTAssertFalse(HighlightSoundPlan(route: nil, cached: signals).matches)
        XCTAssertTrue(HighlightSoundPlan(route: guest, cached: signals).readVoice)
    }

    func testSavedPhraseTracksStayIndependentAndInvalidateAReviewOnReroute() throws {
        let item = recording(["Game", "Host mic", "Guest mic"])
        var p = Project(name: "Review")
        p.media = [item]
        let clip = Clip(mediaID: item.id, start: .zero, duration: Time(seconds: 6))
        p.tracks[0].clips = [clip]
        let transcript = Transcript(mediaID: item.id, locale: "en", words: [
            TranscriptWord(text: "Thanks", start: .zero, duration: Time(seconds: 0.2))
        ])
        let context = try XCTUnwrap(HighlightContext(clip: clip, in: p, path: [], transcript: transcript, savedStreams: [1]))
        XCTAssertTrue(context.matches(p, path: [], transcript: transcript, savedStreams: [1]))
        XCTAssertFalse(context.matches(p, path: [], transcript: transcript, savedStreams: [2]))
        XCTAssertFalse(context.matches(p, path: [], transcript: transcript))
        XCTAssertEqual(HighlightRoute.phraseSource([1, 2], count: 3), "Phrases use saved words from tracks 2, 3.")
        XCTAssertTrue(HighlightRoute.phraseSource(nil, count: 3).contains("unknown"))
        XCTAssertTrue(HighlightRoute.phraseSource([3], count: 3).contains("unknown"))
    }

    func testOutOfOrderBuffersAndDelayedMicrophoneKeepSourceSeconds() throws {
        var clock = HighlightClock()
        let rate = 8_000.0
        let first = try XCTUnwrap(clock.align(start: 2, frames: 8000, rate: rate, length: 6))
        XCTAssertEqual(first.gap, 16_000)
        XCTAssertEqual(first.samples, 0..<8000)
        let next = try XCTUnwrap(clock.align(start: 2.75, frames: 4000, rate: rate, length: 6))
        XCTAssertEqual(next.samples, 2000..<4000)
        let repeatPacket = try XCTUnwrap(clock.align(start: 2, frames: 8000, rate: rate, length: 6))
        XCTAssertTrue(repeatPacket.samples.isEmpty)
        let last = try XCTUnwrap(clock.align(start: 5.5, frames: 8000, rate: rate, length: 6))
        XCTAssertEqual(last.gap, 18_000)
        XCTAssertEqual(last.samples, 0..<4000)
        XCTAssertEqual(clock.position, 48_000)
        XCTAssertNil(clock.align(start: .nan, frames: 1, rate: rate, length: 6))
    }

    func testLongRecordingAndNegativePrerollDoNotAccumulateDrift() throws {
        var clock = HighlightClock()
        let rate = 11_025.0, start = 6 * 3600.0
        let first = try XCTUnwrap(clock.align(start: -0.001, frames: 48, rate: rate, length: start + 60))
        XCTAssertEqual(first.samples, 11..<48)
        for n in 0..<300 {
            let t = start + Double(n * 1024) / rate
            let packet = try XCTUnwrap(clock.align(start: t, frames: 1024, rate: rate, length: start + 60))
            XCTAssertEqual(packet.samples.count, 1024)
            if n > 0 { XCTAssertEqual(packet.gap, 0) }
        }
        XCTAssertEqual(clock.position, Int(start * rate) + 300 * 1024)
    }

    func testReversedTrimAndRepeatOnlyMarkChosenOccurrence() throws {
        let item = recording(["Mic"])
        var p = Project(name: "Review")
        p.media = [item]
        let first = Clip(mediaID: item.id, start: .zero, duration: Time(seconds: 30))
        var second = Clip(mediaID: item.id, start: Time(seconds: 50), duration: Time(seconds: 5),
                          sourceStart: Time(seconds: 10), speed: 2)
        second.reversed = true
        p.tracks[0].clips = [first, second]
        let context = try XCTUnwrap(HighlightContext(clip: second, in: p, path: [], transcript: nil))
        XCTAssertTrue(context.matches(p, path: [], transcript: nil))
        let hit = Highlight(range: TimeRange(start: Time(seconds: 12), end: Time(seconds: 16)),
                            peak: Time(seconds: 14), score: 1)
        XCTAssertEqual(HighlightReview.jump(hit, clip: second, rate: .fps30), Time(seconds: 53))
        let added = try p.addHighlightMarkers([hit], mediaID: item.id, clipIDs: [second.id])
        XCTAssertEqual(added.map(\.time), [Time(seconds: 52)])
        XCTAssertFalse(context.matches(p, path: [UUID()], transcript: nil))
        p.media[0].fileName = "replacement.mov"
        XCTAssertFalse(context.matches(p, path: [], transcript: nil))
        p.media[0] = item
        p.tracks[0].clips[1].sourceStart = Time(seconds: 5)
        XCTAssertFalse(context.matches(p, path: [], transcript: nil))
    }

    func testIrregularFramesAndRankingReusePreserveSourceSeconds() {
        var video = HighlightVideoAccumulator()
        for sample in [0.0, 0.21, 0.39, 1.6, 2.85, 4.13, 4.38] {
            video.add(time: Time(seconds: sample), histogram: sample < 4 ? [1, 0] : [0, 1])
        }
        let data = HighlightSignals(mediaID: UUID(), duration: Time(seconds: 6), video: video.finish(seconds: 6))
        XCTAssertGreaterThan(data.video?.motion[4] ?? 0, 0)
        XCTAssertEqual(data.video?.motion[3], 0)
        var options = HighlightOptions()
        let ranking = HighlightRanking(data, words: [], options: options)
        options.settings.threshold = 0.1
        options.settings.maxCount = 1
        XCTAssertTrue(ranking.matches(options))
        let range = TimeRange(start: .zero, duration: data.duration)
        let cached = HighlightReview(ranking: ranking, settings: options.settings, range: range, rate: .ntsc30)
        let full = HighlightReview(signals: data, words: [], options: options, range: range, rate: .ntsc30)
        XCTAssertEqual(cached.items, full.items)
        XCTAssertEqual(cached.bars, full.bars)
        options.weights[.motion] = 0
        XCTAssertFalse(ranking.matches(options))
    }
}
