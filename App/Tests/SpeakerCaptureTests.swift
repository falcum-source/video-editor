import XCTest
@testable import Editor

final class SpeakerCaptureTests: XCTestCase {
    private func tone(_ hz: Double, gain: Double = 1) -> [Float] {
        (0..<12000).map { i in
            let angle = Double(i) * hz * 2 * Double.pi / 48000
            return Float(gain * (0.2 * sin(angle) + 0.1 * sin(2 * angle)))
        }
    }

    private func captured(_ first: [Float], _ second: [Float]) -> SpeakerCapture {
        var capture = SpeakerCapture()
        capture.add(first[...], stream: 2, complete: true)
        capture.add(second[...], stream: 5, complete: true)
        return capture
    }

    func testStrongUnpitchedInterferenceVetoesCleanMicInEitherOrder() {
        let voice = tone(120)
        var seed: UInt32 = 42
        let interference = (0..<voice.count).map { _ -> Float in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return Float(seed) / Float(UInt32.max) * 0.4 - 0.2
        }
        XCTAssertNil(SpeakerReading.measure(interference[...]))
        for capture in [captured(voice, interference), captured(interference, voice)] {
            XCTAssertNil(capture.resolve(mediaID: UUID(), microphoneCount: 2))
        }
    }

    func testBriefInterjectionAndLateStartingTrackCanOnlyVeto() {
        let voice = tone(120)
        var burst = [Float](repeating: 0, count: voice.count)
        burst.replaceSubrange(6000..<6960, with: tone(210, gain: 0.4).prefix(960))
        XCTAssertNil(captured(voice, burst).resolve(mediaID: UUID(), microphoneCount: 2))
        var late = SpeakerCapture()
        late.add(voice[...], stream: 0, complete: true)
        late.add(burst[6000...], stream: 1, complete: false)
        XCTAssertNil(late.resolve(mediaID: UUID(), microphoneCount: 2))
        var partial = SpeakerCapture()
        partial.add(voice[1000...], stream: 0, complete: false)
        XCTAssertNil(partial.resolve(mediaID: UUID(), microphoneCount: nil))
    }

    func testSameVoiceMovingToAnotherMicNeedsConfirmationOnThatInput() throws {
        let id = UUID()
        let voice = tone(120)
        let copy = tone(120, gain: 0.06)
        let a = try XCTUnwrap(captured(voice, copy).resolve(mediaID: id, microphoneCount: 2))
        let b = try XCTUnwrap(captured(copy, voice).resolve(mediaID: id, microphoneCount: 2))
        // A mix without a clear lead provides no evidence about which mic won.
        XCTAssertNil(captured(voice, tone(120, gain: 0.2)).resolve(mediaID: id, microphoneCount: 2))
        var words: [(SpeakerReading, Int?)] = [(a, 3), (a, nil), (a, nil), (b, nil), (b, nil)]
        XCTAssertEqual(SpeakerReading.labels(words, reserved: [], inferred: []), [3, 3, 3, nil, nil])
        words[3].1 = 3
        XCTAssertEqual(SpeakerReading.labels(words, reserved: [], inferred: []), [3, 3, 3, 3, 3])
    }

    func testQuietBleedIsDifferentFromASecondClearVoice() {
        let voice = tone(120)
        let bleed = captured(voice, tone(120, gain: 0.06))
        XCTAssertNotNil(bleed.resolve(mediaID: UUID(), microphoneCount: 2))
        XCTAssertNil(captured(voice, tone(210, gain: 0.06)).resolve(mediaID: UUID(), microphoneCount: 2))
        XCTAssertNil(captured(voice, voice).resolve(mediaID: UUID(), microphoneCount: nil))
    }

    func testQuietIndependentVoiceWithNearMatchingPitchAndEnvelope() {
        let voice = tone(120)
        let overlap = tone(125, gain: 0.06)
        let id = UUID()
        for pair in [captured(voice, overlap), captured(overlap, voice)] {
            // The ordinary pitch and timbre check cannot tell these apart.
            XCTAssertNotNil(pair.resolve(mediaID: id, microphoneCount: nil))
            XCTAssertNil(pair.resolve(mediaID: id, microphoneCount: 2))
        }
    }

    func testRapidAlternationKeepsRealDelayedCopiesWithEchoAndNoise() throws {
        let file = UUID()
        let direct = tone(120)
        var bleed = [Float](repeating: 0, count: direct.count)
        for i in bleed.indices {
            let copy = i >= 443 ? -0.06 * direct[i - 443] : 0
            let echo = i >= 775 ? 0.021 * direct[i - 775] : 0
            bleed[i] = copy + echo + Float((i * 17) % 37 - 18) * 0.00004
        }
        // Non-zero slice bounds match the later words of a decoder window.
        let streamA = direct + bleed, streamB = bleed + direct
        var readings: [(SpeakerReading, Int?)] = []
        for i in 0..<6 {
            let offset = (i % 2) * direct.count
            var capture = SpeakerCapture()
            capture.add(streamA[offset..<(offset + direct.count)], stream: 0, complete: true)
            capture.add(streamB[offset..<(offset + direct.count)], stream: 1, complete: true)
            let reading = try XCTUnwrap(capture.resolve(mediaID: file, microphoneCount: 2))
            XCTAssertEqual(reading.microphone?.stream, i % 2)
            readings.append((reading, nil))
        }
        XCTAssertEqual(SpeakerReading.labels(readings, reserved: []), [0, 1, 0, 1, 0, 1])
    }

    func testSeparateMicrophoneEvidenceIsScopedToTheFileAndNeedsAllInputs() throws {
        let voice = tone(120)
        let silent = [Float](repeating: 0, count: voice.count)
        let source = UUID()
        let first = captured(voice, silent), second = captured(silent, voice)
        let a = try XCTUnwrap(first.resolve(mediaID: source, microphoneCount: 2))
        let b = try XCTUnwrap(second.resolve(mediaID: source, microphoneCount: 2))
        XCTAssertEqual(a.microphone, SpeakerMicrophone(mediaID: source, stream: 2))
        XCTAssertEqual(b.microphone, SpeakerMicrophone(mediaID: source, stream: 5))
        XCTAssertNotEqual(a.microphone, first.resolve(mediaID: UUID(), microphoneCount: 2)?.microphone)
        XCTAssertNil(first.resolve(mediaID: source, microphoneCount: 3)?.microphone)
        XCTAssertNil(first.resolve(mediaID: source, microphoneCount: nil)?.microphone)
    }

    func testQuietUnpitchedInterjectionIsNotMicrophoneBleed() {
        let voice = tone(120)
        var burst = [Float](repeating: 0, count: voice.count)
        // 40 ms, 24 dB below the lead. Too short to produce its own pitch estimate.
        burst.replaceSubrange(4800..<6720, with: tone(210, gain: 0.06).prefix(1920))
        XCTAssertNil(SpeakerReading.measure(burst[...]))
        for capture in [captured(voice, burst), captured(burst, voice)] {
            XCTAssertNil(capture.resolve(mediaID: UUID(), microphoneCount: 2))
            XCTAssertNotNil(capture.resolve(mediaID: UUID(), microphoneCount: nil))
        }
        let noise = burst.map { $0 * 0.1 }
        XCTAssertNotNil(captured(voice, noise).resolve(mediaID: UUID(), microphoneCount: 2))
    }

    func testLongWordRejectsQuietUnpitchedInterjectionButAllowsSilenceAndBleed() {
        let voice = Array(repeating: tone(120), count: 10).flatMap { $0 } // 2.5 seconds
        let silent = [Float](repeating: 0, count: voice.count)
        var burst = silent
        var seed: UInt32 = 42
        // A quarter second at about 6% of the lead RMS. Above the relative
        // noise floor across this word, but too quiet for the peak veto.
        for i in 48_000..<60_000 {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            burst[i] = (Float(seed) / Float(UInt32.max) - 0.5) * 0.033
        }
        XCTAssertNil(SpeakerReading.measure(burst[...]))
        let id = UUID()
        for capture in [captured(voice, burst), captured(burst, voice)] {
            XCTAssertNotNil(capture.resolve(mediaID: id, microphoneCount: nil))
            XCTAssertNil(capture.resolve(mediaID: id, microphoneCount: 2))
        }
        XCTAssertEqual(captured(voice, silent).resolve(mediaID: id, microphoneCount: 2)?.microphone?.stream, 2)
        let bleed = voice.map { $0 * 0.06 }
        XCTAssertEqual(captured(bleed, voice).resolve(mediaID: id, microphoneCount: 2)?.microphone?.stream, 5)
    }

    func testDelayedBleedWithQuietEdgesKeepsTheLeadingMic() {
        let voice = [Float](repeating: 0, count: 1440) + tone(120) + [Float](repeating: 0, count: 1920)
        let bleed = [Float](repeating: 0, count: 240) + voice.dropLast(240).map { $0 * 0.06 }
        let result = captured(bleed, voice).resolve(mediaID: UUID(), microphoneCount: 2)
        XCTAssertEqual(result?.microphone?.stream, 5)
    }

    func testQuietSyllablesRequireRepeatedEvidenceFromTwoIsolatedMics() throws {
        let gap = [Float](repeating: 0, count: 4_800)
        let voice = gap + tone(120, gain: 0.017) + gap
        let silence = [Float](repeating: 0, count: voice.count)
        let bleed = [Float](repeating: 0, count: 240) + voice.dropLast(240).map { $0 * 0.06 }
        let file = UUID()
        XCTAssertNil(SpeakerReading.measure(voice[...]))
        XCTAssertNil(captured(voice, silence).resolve(mediaID: file, microphoneCount: nil))
        XCTAssertNil(captured(voice, silence).resolve(mediaID: file, microphoneCount: 3))
        let a = try XCTUnwrap(captured(voice, bleed).resolve(mediaID: file, microphoneCount: 2))
        let b = try XCTUnwrap(captured(bleed, voice).resolve(mediaID: file, microphoneCount: 2))
        XCTAssertEqual(a.microphone?.stream, 2)
        XCTAssertEqual(b.microphone?.stream, 5)
        XCTAssertLessThan(a.level, -50)
        let solo = [(a, 7 as Int?), (a, nil), (a, nil), (a, nil)]
        XCTAssertEqual(SpeakerReading.labels(solo, reserved: []), [7, nil, nil, nil])
        let both = [a, a, b, b, a, b].map { ($0, nil as Int?) }
        XCTAssertEqual(SpeakerReading.labels(both, reserved: []), [0, 0, 1, 1, 0, 1])
    }

    func testQuietMicRejectsHumNoiseAndCompetingSpeech() {
        let gap = [Float](repeating: 0, count: 4_800)
        let voice = gap + tone(120, gain: 0.017) + gap
        let silence = [Float](repeating: 0, count: voice.count)
        let other = tone(212, gain: 0.001) + gap + gap
        let buzz = tone(120, gain: 0.017)
        var seed: UInt32 = 314
        let noise = voice.map { _ -> Float in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return (Float(seed) / Float(UInt32.max) - 0.5) * 0.008
        }
        let overlap = zip(voice, gap + tone(212, gain: 0.008) + gap).map(+)
        XCTAssertTrue(SpeechOverlap.likely(overlap[...], quietMic: true))
        for pair in [(voice, other), (other, voice), (buzz, Array(silence.prefix(buzz.count))),
                     (noise, silence), (overlap, silence), (voice.map { $0 * 0.1 }, silence)] {
            XCTAssertNil(captured(pair.0, pair.1).resolve(mediaID: UUID(), microphoneCount: 2))
        }
    }

    func testCorruptedSecondTrackIsNotSilence() {
        var other = [Float](repeating: 0, count: 12000)
        other[4800] = .nan
        XCTAssertNil(captured(tone(120), other).resolve(mediaID: UUID(), microphoneCount: 2))
    }

    func testGameAndMixedTracksAreNotIndividualMicrophones() {
        XCTAssertTrue(SpeakerCapture.individualMic(channels: 1, name: nil))
        XCTAssertTrue(SpeakerCapture.individualMic(channels: 2, name: "Mic B"))
        XCTAssertFalse(SpeakerCapture.individualMic(channels: 2, name: nil))
        for name in ["Game", "Voice mix", "Desktop", "Party Chat", "Discord", "Master"] {
            XCTAssertFalse(SpeakerCapture.individualMic(channels: 1, name: name))
        }
    }

    func testLongVoiceDoesNotHideAnIndependentReplyBelowWholeWordFloor() {
        let direct = Array(repeating: tone(120), count: 10).flatMap { $0 }.map { $0 * 0.4 }
        let id = UUID()
        for start in [0, 54321, direct.count - 8640] {
            var reply = [Float](repeating: 0, count: direct.count)
            reply.replaceSubrange(start..<(start + 8640), with: tone(205, gain: 0.014).prefix(8640))
            // The whole word is over 36 dB down, but locally this is real speech.
            XCTAssertLessThan(reply.reduce(0) { $0 + $1 * $1 } * 4000, direct.reduce(0) { $0 + $1 * $1 })
            for pair in [captured(direct, reply), captured(reply, direct)] {
                XCTAssertNotNil(pair.resolve(mediaID: id, microphoneCount: nil))
                XCTAssertNil(pair.resolve(mediaID: id, microphoneCount: 2))
            }
        }
    }

    func testLongWordGatedCopiesAndTonalHumDoNotCostTheLead() {
        let direct = Array(repeating: tone(120), count: 10).flatMap { $0 }.map { $0 * 0.4 }
        for hz in [120, 205] {
            var gated = [Float](repeating: 0, count: direct.count)
            for i in 30000..<38640 {
                gated[i] = hz == 120 ? -0.035 * direct[i - 960] :
                    Float(0.0028 * sin(2 * Double.pi * Double(i * hz) / 48000))
            }
            let file = UUID()
            XCTAssertEqual(captured(gated, direct).resolve(mediaID: file, microphoneCount: 2)?.microphone?.stream, 5)
            XCTAssertEqual(captured(direct, gated).resolve(mediaID: file, microphoneCount: 2)?.microphone?.stream, 2)
        }
    }
}
