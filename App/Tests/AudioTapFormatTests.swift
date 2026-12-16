import AVFoundation
import EditorCore
import MediaToolbox
import XCTest
@testable import Editor

final class AudioTapFormatTests: XCTestCase {
    private func prepare(_ tap: AudioEffectsTapContext, channels: UInt32) throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                                 channels: channels, interleaved: true))
        tap.prepare(maxFrames: 32, format: format.streamDescription.pointee)
    }

    private func run(_ tap: AudioEffectsTapContext, channels: UInt32, frames: Int = 32,
                     start: CMTime = .zero) -> [Float] {
        var samples = [Float](repeating: 1, count: frames * Int(channels))
        samples.withUnsafeMutableBytes { bytes in
            let buffer = AudioBuffer(mNumberChannels: channels, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: buffer)
            let range = CMTimeRange(start: start, duration: CMTime(value: Int64(frames), timescale: 48_000))
            tap.process(&list, frames: frames, timeRange: range, flags: 0)
        }
        return samples
    }

    func testMissingChannelCannotFeedAStalePointerToStereoMeter() throws {
        let meters = AudioMeterBus()
        var lane = AudioLaneProgram()
        lane.meters = meters
        lane.meterSlot = meters.slot()
        lane.stages = [.init(effects: [], gain: 0.5, pan: 1)]
        let tap = AudioEffectsTapContext(lane)
        try prepare(tap, channels: 2)
        // Unprotected audio can continue on the expected clock.
        XCTAssertEqual(run(tap, channels: 2, start: .invalid)[1], 0.5, accuracy: 0.00001)
        // A stale format is left alone. Only the new mono prepare may resume processing.
        XCTAssertTrue(run(tap, channels: 1).allSatisfy { $0 == 1 })
        try prepare(tap, channels: 1)
        XCTAssertTrue(run(tap, channels: 1).allSatisfy { $0 == 0.5 })
        try prepare(tap, channels: 2)
        let stereo = run(tap, channels: 2)
        for i in stride(from: 0, to: stereo.count, by: 2) {
            XCTAssertEqual(stereo[i], 0, accuracy: 0.00001)
            XCTAssertEqual(stereo[i + 1], 0.5, accuracy: 0.00001)
        }
    }

    func testCensoredLaneNeverPassesThroughUnprocessedSpeechOnFormatChange() throws {
        var p = Project(name: "Mic")
        let mic = MediaItem(name: "Take", kind: .audio, fileName: "mic.wav", duration: Time(seconds: 3), hasAudio: true)
        p.media = [mic]
        let clip = try p.insert(media: mic.id, inTrack: p.audioTracks[0].id, at: .zero)
        let word = TranscriptWord(text: "secret", start: Time(seconds: 1), duration: Time(seconds: 1))
        let files = [mic.id: Transcript(mediaID: mic.id, locale: "en", words: [word])]
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let hit = try XCTUnwrap(p.censorHits(files, cleanup: cleanup).first)
        try p.autoCensor(files, choices: [hit.id: .mute], cleanup: cleanup, pitch: 880, level: 0.2)
        var lane = AudioLaneProgram()
        lane.add(try XCTUnwrap(p.clip(clip.id)))
        let tap = AudioEffectsTapContext(lane)
        try prepare(tap, channels: 2)
        XCTAssertTrue(run(tap, channels: 2, start: .invalid).allSatisfy { $0 == 0 })
        XCTAssertTrue(run(tap, channels: 2).allSatisfy { $0 == 1 })
        XCTAssertTrue(run(tap, channels: 2, start: .indefinite).allSatisfy { $0 == 0 })
        XCTAssertTrue(run(tap, channels: 1).allSatisfy { $0 == 0 })
        XCTAssertTrue(run(tap, channels: 2, frames: 64).allSatisfy { $0 == 0 })
        tap.unprepare()
        XCTAssertTrue(run(tap, channels: 2).allSatisfy { $0 == 0 })
        try prepare(tap, channels: 2)
        XCTAssertTrue(run(tap, channels: 2).allSatisfy { $0 == 1 }, "Validated audio outside the word stays intact")
    }
}
