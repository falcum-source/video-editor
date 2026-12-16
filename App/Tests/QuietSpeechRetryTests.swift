import EditorCore
import XCTest
@testable import Editor

final class QuietSpeechRetryTests: XCTestCase {
    private let rate = 16_000.0

    /// Irregular low vowels and brief higher consonants, below the speech
    /// threshold in the original but audible above the silence floor.
    private func phrase(level: Double) -> [Float] {
        let lengths = [13, 9, 16, 19, 11, 18, 8, 12, 15, 10, 20, 9, 14, 18, 16, 13, 19, 8, 11, 14]
        var samples = [Float](repeating: 0, count: 96_000)
        var frame = 0
        for (index, length) in lengths.enumerated() {
            for n in 0..<(length * 2 / 3) where frame + n < 300 {
                let frequency = n < 2 ? 2200.0 : Double(340 + (index % 4) * 50)
                for j in 0..<320 {
                    samples[(frame + n) * 320 + j] = Float(level * sin(2 * .pi * frequency * Double(j) / rate))
                }
            }
            frame += length
        }
        return samples
    }

    func testQuietOpeningGetsAnOnDeviceRetryBeforeALoudFinalPhrase() throws {
        let quiet = phrase(level: 0.0025)
        let duration = Time(seconds: 15)
        let closing = TranscribedWord(text: "Finally.", start: Time(seconds: 14), duration: Time(seconds: 0.5))
        let chunk = try XCTUnwrap(SpeechPass.recoveryChunks(duration: duration, words: [closing]).first)
        XCTAssertEqual(chunk.range, TimeRange(start: .zero, duration: Time(seconds: 6)))
        var full = quiet + [Float](repeating: 0, count: 9 * 16000)
        for i in (14 * 16000)..<(14 * 16000 + 8000) { full[i] = Float(0.2 * sin(Double(i) * 0.2)) }
        let first = SpeechPresence.analyze(full, sampleRate: rate)
        XCTAssertFalse(first.mayHaveSpeech)
        XCTAssertFalse(SpeechPresence.analyze(quiet, sampleRate: rate).mayHaveSpeech)
        XCTAssertNil(SpeechPass.recoveryAudio(quiet, sampleRate: rate, firstPass: first, onDevice: false))
        let retry = try XCTUnwrap(SpeechPass.recoveryAudio(quiet, sampleRate: rate, firstPass: first, onDevice: true))
        XCTAssertTrue(retry.boosted)
        XCTAssertEqual(retry.samples.count, quiet.count)
        XCTAssertEqual(retry.samples, quiet.map { $0 * 16 })
        XCTAssertTrue(SpeechPresence.analyze(retry.samples, sampleRate: rate).mayHaveSpeech)
        let opening = TranscribedWord(text: "Welcome.", start: Time(seconds: 0.3), duration: Time(seconds: 0.5))
        XCTAssertEqual(SpeechPass.recovered([(chunk, [opening])], retaining: [closing], duration: duration), [opening, closing])
    }

    func testEarlierEmptyChunkCanRecoverWithoutMovingTheFinalWords() throws {
        let chunks = SpeechPass.chunks(for: Time(seconds: 56.67))
        let first = try XCTUnwrap(chunks.first)
        let last = try XCTUnwrap(chunks.last)
        let audio = phrase(level: 0.0025)
        let initial = SpeechPresence.analyze(audio, sampleRate: rate)
        let retries = SpeechPass.recoveryChunks(duration: first.range.duration, words: [])
        let attempt = try XCTUnwrap(retries.first)
        let retry = try XCTUnwrap(SpeechPass.recoveryAudio(audio, sampleRate: rate, firstPass: initial, onDevice: true))
        let gaps = SpeechPass.possibleGaps(retry.samples, sampleRate: rate, offset: first.range.start)
        XCTAssertFalse(gaps.isEmpty)
        let word = TranscribedWord(text: "Start.", start: Time(seconds: 0.2), duration: Time(seconds: 0.4))
        let recovered = SpeechPass.recovered([(attempt, [word])], retaining: [], duration: first.range.duration)
        let finalStart = Time(seconds: 56.4)
        let final = TranscribedWord(text: "End.", start: finalStart - last.range.start, duration: Time(seconds: 0.25))
        let merged = SpeechPass.join([(first, recovered), (last, [final])])
        XCTAssertEqual(merged.map(\.start), [word.start, finalStart])
        XCTAssertFalse(SpeechPass.unresolvedGaps(gaps, after: merged).contains { $0.contains(word.start) })
    }

    func testSilenceHissAndRepeatedBassWithHighNotesAreNotBoosted() {
        var music = [Float](repeating: 0, count: 96_000)
        for i in music.indices {
            let beat = Double(i % 8000) / 8000
            let phase = beat.truncatingRemainder(dividingBy: 0.5)
            let tone = beat < 0.5 ? 400.0 : 1600.0
            music[i] = Float(0.002 * exp(-6 * phase) * sin(2 * .pi * tone * Double(i) / rate))
        }
        let hiss = music.indices.map { Float(0.002 * sin(Double($0 * $0))) }
        for samples in [[Float](repeating: 0, count: 96_000), phrase(level: 0.0003), hiss, music] {
            let presence = SpeechPresence.analyze(samples, sampleRate: rate)
            XCTAssertNil(SpeechPass.recoveryAudio(samples, sampleRate: rate, firstPass: presence, onDevice: true))
        }
    }

    func testExistingSpeechAndShortGapsKeepTheirOriginalTreatment() throws {
        let speech = phrase(level: 0.1)
        let first = SpeechPresence.analyze(speech, sampleRate: rate)
        XCTAssertTrue(first.mayHaveSpeech)
        let retry = try XCTUnwrap(SpeechPass.recoveryAudio(speech, sampleRate: rate, firstPass: first, onDevice: true))
        XCTAssertFalse(retry.boosted)
        XCTAssertEqual(retry.samples, speech)
        let quiet = phrase(level: 0.0025)
        XCTAssertNotNil(SpeechPass.recoveryAudio(quiet, sampleRate: rate, firstPass: first, onDevice: true))
        XCTAssertNil(SpeechPass.recoveryAudio(Array(quiet.prefix(48_000)), sampleRate: rate, firstPass: first, onDevice: true))
    }
}
