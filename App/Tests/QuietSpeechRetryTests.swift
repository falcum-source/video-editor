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

    func testOneLocalRestartAfterLongSilenceCanHearTheReplyBeforeTheFinalWord() throws {
        let silence = SpeechPresence.analyze([Float](repeating: 0, count: 240_000), sampleRate: rate)
        let voice = phrase(level: 0.15)
        for seconds in [56.0, 316.0] {
            let chunks = SpeechPass.chunks(for: Time(seconds: seconds))
            var budget = SpeechPass.RetryBudget()
            // Two unsuccessful 15 s windows, then whole requests of
            // verified silence. The reply starts after two seconds of overlap.
            for chunk in chunks.prefix(2) {
                for _ in SpeechPass.recoveryChunks(duration: chunk.range.duration, words: [], onDevice: true) {
                    XCTAssertTrue(budget.beginRetry())
                }
            }
            XCTAssertFalse(budget.canRetry)
            for _ in chunks.dropFirst(2).dropLast(2) { budget.observeSilence(silence) }
            let reply = chunks[chunks.count - 2]
            var samples = [Float](repeating: 0, count: 240_000)
            samples.replaceSubrange(32_000..<128_000, with: voice)
            let presence = SpeechPresence.analyze(samples, sampleRate: rate)
            let retry = try XCTUnwrap(SpeechPass.recoveryChunks(duration: reply.range.duration, words: [], onDevice: true).first)
            XCTAssertNotNil(SpeechPass.recoveryAudio(Array(samples.prefix(96_000)), sampleRate: rate,
                                                       firstPass: presence, onDevice: true))
            XCTAssertTrue(budget.beginRetry())
            let answer = TranscribedWord(text: "Bienvenido.", start: Time(seconds: 2.3), duration: Time(seconds: 0.3))
            let recovered = SpeechPass.recovered([(retry, [answer])], retaining: [], duration: reply.range.duration)
            let final = TranscribedWord(text: "完了", start: Time(seconds: 3.7), duration: Time(seconds: 0.3))
            let joined = SpeechPass.join([(reply, recovered), (try XCTUnwrap(chunks.last), [final])])
            XCTAssertEqual(joined.map(\.text), ["Bienvenido.", "完了"])
            XCTAssertEqual(joined.first?.start, Time(seconds: seconds - 14.7))
            XCTAssertEqual(joined.last?.end, Time(seconds: seconds))
        }
    }

    func testSilenceNeverRestartsStalledServiceOrRepeatedlyRearmsRetries() {
        let silence = SpeechPresence(seconds: 15)
        var budget = SpeechPass.RetryBudget()
        for _ in 0..<6 { XCTAssertTrue(budget.beginRetry()) }
        budget.observeSilence(SpeechPresence(loudestDB: -59, seconds: 15))
        budget.observeSilence(SpeechPresence(seconds: 1))
        XCTAssertFalse(budget.beginRetry())
        budget.observeSilence(silence)
        XCTAssertTrue(budget.beginRetry())
        for _ in 0..<100 {
            budget.observeSilence(silence)
            XCTAssertFalse(budget.beginRetry())
        }
        budget.heardWords()
        XCTAssertTrue(budget.beginRetry())
        budget.timedOut()
        budget.heardWords()
        budget.observeSilence(silence)
        XCTAssertFalse(budget.beginRetry())
    }

    func testLastPartialChunkCanRecoverSpeechBeyondOverlapBeforeTheFinalWord() throws {
        let chunks = SpeechPass.chunks(for: Time(seconds: 56.67))
        let last = try XCTUnwrap(chunks.last)
        XCTAssertEqual(last.range.start, Time(seconds: 52))
        // The timestamp is just before a PCM boundary, so its sample index rounds up.
        let closing = TranscribedWord(text: "End.", start: Time(seconds: 3.9199998), duration: Time(seconds: 0.4))
        // The previous request ended at 54 s. Only this one hears the phrase
        // beginning at 54.1 s and ending just before the final recognised word.
        var samples = [Float](repeating: 0, count: 74_720)
        samples.replaceSubrange(33_600..<62_720, with: phrase(level: 0.15).prefix(29_120))
        samples.replaceSubrange(62_720..<69_120, with: phrase(level: 0.2).prefix(6_400))
        let first = SpeechPresence.analyze(samples, sampleRate: rate)
        XCTAssertTrue(first.mayHaveSpeech)
        let attempts = SpeechPass.recoveryChunks(duration: last.range.duration, words: [closing], onDevice: true,
                                                 firstPassMayHaveSpeech: first.mayHaveSpeech, finalChunk: true)
        let attempt = try XCTUnwrap(attempts.first)
        XCTAssertEqual(attempts.count, 1)
        XCTAssertEqual(attempt.range, TimeRange(start: .zero, end: closing.start))
        let block = Array(samples.prefix(62_720))
        let audio = try XCTUnwrap(SpeechPass.recoveryAudio(block, sampleRate: rate, firstPass: first, onDevice: true))
        XCTAssertFalse(audio.boosted)
        XCTAssertEqual(audio.samples, block)
        let window = TimeRange(start: last.range.start, duration: attempt.range.duration)
        let gaps = SpeechPass.possibleGaps(block, sampleRate: rate, window: window)
        XCTAssertEqual(gaps.last?.end, last.range.start + closing.start)
        let old = TranscribedWord(text: "Again.", start: Time(seconds: 13.5), duration: Time(seconds: 0.4))
        let previous = chunks[chunks.count - 2]
        let prior = SpeechPass.join([(previous, [old]), (last, [closing])])
        let missed = SpeechPass.unresolvedGaps(gaps, after: prior)
        XCTAssertEqual(missed.count, 1)
        let id = UUID()
        let saved = TranscriptWord(text: "Welcome.", start: Time(seconds: 54.1), duration: Time(seconds: 0.5))
        let file = Transcript(mediaID: id, locale: "en", words: [saved])
        let request = TranscriptRequest(source: id, locale: .current, localOnly: true, project: Project(name: "Interview"),
                                        files: [id: file], streams: { _ in [1] })
        XCTAssertEqual(request.missedSavedWord(id, gaps: missed), saved.start)
        let echo = TranscribedWord(text: "Again", start: Time(seconds: 0.52), duration: Time(seconds: 0.41))
        let answer = TranscribedWord(text: "Welcome.", start: Time(seconds: 2.1), duration: Time(seconds: 0.5))
        let restored = SpeechPass.recovered([(attempt, [echo, answer])], retaining: [closing], duration: last.range.duration)
        let joined = SpeechPass.join([(previous, [old]), (last, restored)])
        XCTAssertEqual(joined.map(\.text), ["Again.", "Welcome.", "End."])
        XCTAssertEqual(joined.map(\.start), [52.5, 54.1, 55.9199998].map { Time(seconds: $0) })
        XCTAssertTrue(SpeechPass.unresolvedGaps(gaps, after: joined).isEmpty)
    }

    func testFinalReviewWindowsStayBoundedAndSkipSilence() throws {
        let duration = Time(seconds: 10)
        let words = [3.0, 6.5].map { TranscribedWord(text: "Here", start: Time(seconds: $0), duration: Time(seconds: 0.5)) }
        for (local, final, speech) in [(false, false, true), (true, false, true), (true, true, false)] {
            XCTAssertTrue(SpeechPass.recoveryChunks(duration: duration, words: words, onDevice: local,
                                                     firstPassMayHaveSpeech: speech, finalChunk: final).isEmpty)
        }
        let attempts = SpeechPass.recoveryChunks(duration: duration, words: words, onDevice: true, finalChunk: true)
        XCTAssertEqual(attempts.map(\.range), [TimeRange(start: .zero, end: words[0].start),
                                               TimeRange(start: words[1].end, end: duration)])
        let strong = phrase(level: 0.15)
        let initial = SpeechPresence.analyze(strong, sampleRate: rate)
        let blank = [Float](repeating: 0, count: 48_000)
        let quiet = Array(phrase(level: 0.0025).prefix(48_000))
        for block in [blank, quiet] {
            XCTAssertNil(SpeechPass.recoveryAudio(block, sampleRate: rate, firstPass: initial, onDevice: true))
        }
        // Two overlapping voices at different pitches retain their relative levels.
        var mixed = Array(strong.prefix(48_000))
        for i in 8_000..<48_000 { mixed[i] += 0.25 * strong[(i - 8_000) * 2] }
        let retry = try XCTUnwrap(SpeechPass.recoveryAudio(mixed, sampleRate: rate, firstPass: initial, onDevice: true))
        XCTAssertEqual(mixed, retry.samples)
        XCTAssertFalse(retry.boosted)
    }

    func testShortReplyBeforeLastWordGetsLocalReviewOnEitherRecognitionRoute() throws {
        let strong = phrase(level: 0.15)
        for seconds in [56.0, 56.67, 316.0] {
            let duration = Time(seconds: seconds)
            let chunks = SpeechPass.chunks(for: duration)
            let last = try XCTUnwrap(chunks.last)
            let closing = TranscribedWord(text: "終わり", start: last.range.duration - Time(seconds: 0.45),
                                           duration: Time(seconds: 0.4))
            let end = Int((closing.start.seconds * rate).rounded())
            for count in [19_200, 22_400] {
                // Only the last request hears this 1.2 or 1.4 s reply.
                var samples = [Float](repeating: 0, count: end + 7200)
                samples.replaceSubrange((end - count)..<end, with: strong.prefix(count))
                samples.replaceSubrange(end..<(end + 6400), with: strong.prefix(6400))
                let first = SpeechPresence.analyze(samples, sampleRate: rate)
                XCTAssertTrue(first.mayHaveSpeech)
                let block = Array(samples.prefix(end))
                let short = count == 19_200
                XCTAssertEqual(SpeechPresence.analyze(block, sampleRate: rate).mayHaveSpeech, !short)
                for local in [true, false] {
                    let windows = SpeechPass.recoveryChunks(duration: last.range.duration, words: [closing], onDevice: local,
                                                            firstPassMayHaveSpeech: first.mayHaveSpeech, finalChunk: true)
                    XCTAssertEqual(windows.count, 1)
                    let window = try XCTUnwrap(windows.first)
                    XCTAssertEqual(window.range.end, closing.start)
                    if short {
                        XCTAssertNil(SpeechPass.recoveryAudio(block, sampleRate: rate, firstPass: first, onDevice: local))
                    }
                    let audio = try XCTUnwrap(SpeechPass.recoveryAudio(block, sampleRate: rate, firstPass: first,
                                                                        onDevice: local, finalReply: true))
                    XCTAssertEqual(audio.shortReply, short)
                    XCTAssertFalse(audio.boosted)
                    XCTAssertEqual(audio.samples, block)
                    let span = TimeRange(start: last.range.start, duration: window.range.duration)
                    let gaps = SpeechPass.possibleGaps(audio.samples, sampleRate: rate, window: span, shortReply: audio.shortReply)
                    let prior = chunks[chunks.count - 2]
                    let echo = TranscribedWord(text: "Encore", start: Time(seconds: 13.5), duration: Time(seconds: 0.4))
                    let partial = SpeechPass.join([(prior, [echo]), (last, [closing])])
                    let missing = SpeechPass.unresolvedGaps(gaps, after: partial)
                    XCTAssertTrue(missing.contains { $0.contains(duration - Time(seconds: 1.1)) })
                    XCTAssertEqual(missing.last?.end, duration - Time(seconds: 0.45))
                    guard local else { continue } // No second request for a server-only language.
                    let answer = TranscribedWord(text: "نعم", start: closing.start - Time(seconds: 0.8),
                                                  duration: Time(seconds: 0.4))
                    let heard = SpeechPass.recovered([(window, [answer])], retaining: [closing], duration: last.range.duration)
                    let all = SpeechPass.join([(prior, [echo]), (last, heard)])
                    XCTAssertEqual(all.map(\.text), [echo.text, answer.text, closing.text])
                    XCTAssertEqual(all.last?.start, duration - Time(seconds: 0.45))
                    XCTAssertTrue(SpeechPass.unresolvedGaps(gaps, after: all).isEmpty)
                }
            }
        }
    }

    func testShortReplyGateRejectsBriefNoiseAndSteadyPitches() {
        let first = SpeechPresence.analyze(phrase(level: 0.15), sampleRate: rate)
        var seed: UInt64 = 123
        for kind in 0...3 {
            var block = [Float](repeating: 0, count: 56_800)
            var fan = 0.0
            for j in 0..<19_200 {
                let n = j % 4000
                seed = seed &* 6364136223846793005 &+ 1
                fan = 0.94 * fan + Double(seed >> 32) / Double(UInt32.max) - 0.5
                let tone = n < 2400 ? 340.0 : 1600.0
                let music = sin(2 * .pi * tone * Double(j) / rate)
                if n < 2600 {
                    let x = [0, fan, music, exp(-Double(n) / 800) * music][kind]
                    block[37_600 + j] = Float(x * 0.15)
                }
            }
            let segment = SpeechPresence.analyze(block, sampleRate: rate)
            XCTAssertFalse(segment.mayHaveSpeech)
            if kind != 0 { XCTAssertGreaterThanOrEqual(segment.speechLikeSeconds, SpeechPass.shortReplyMinimum) }
            XCTAssertNil(SpeechPass.recoveryAudio(block, sampleRate: rate, firstPass: first, onDevice: true, finalReply: true))
        }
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
        let gaps = SpeechPass.possibleGaps(retry.samples, sampleRate: rate, window: first.range)
        XCTAssertFalse(gaps.isEmpty)
        let word = TranscribedWord(text: "Start.", start: Time(seconds: 0.2), duration: Time(seconds: 0.4))
        let recovered = SpeechPass.recovered([(attempt, [word])], retaining: [], duration: first.range.duration)
        let finalStart = Time(seconds: 56.4)
        let final = TranscribedWord(text: "End.", start: finalStart - last.range.start, duration: Time(seconds: 0.25))
        let merged = SpeechPass.join([(first, recovered), (last, [final])])
        XCTAssertEqual(merged.map(\.start), [word.start, finalStart])
        XCTAssertFalse(SpeechPass.unresolvedGaps(gaps, after: merged).contains { $0.contains(word.start) })
    }

    func testEmptyFinalPartialChunkOnlyRepeatsForAChangedLocalCopy() throws {
        let duration = Time(seconds: 56.67)
        let chunk = try XCTUnwrap(SpeechPass.chunks(for: duration).last)
        XCTAssertEqual(chunk.range.duration, Time(seconds: 4.67))
        XCTAssertTrue(SpeechPass.recoveryChunks(duration: chunk.range.duration, words: []).isEmpty)
        let attempts = SpeechPass.recoveryChunks(duration: chunk.range.duration, words: [], onDevice: true, firstPassMayHaveSpeech: false)
        XCTAssertEqual(attempts.map(\.range), [TimeRange(start: .zero, duration: chunk.range.duration)])
        let quiet = Array(phrase(level: 0.0025).prefix(74_720))
        let first = SpeechPresence.analyze(quiet, sampleRate: rate)
        XCTAssertFalse(first.mayHaveSpeech)
        XCTAssertNil(SpeechPass.recoveryAudio(quiet, sampleRate: rate, firstPass: first, onDevice: false))
        let retry = try XCTUnwrap(SpeechPass.recoveryAudio(quiet, sampleRate: rate, firstPass: first, onDevice: true))
        XCTAssertTrue(retry.boosted)
        XCTAssertEqual(retry.samples.count, quiet.count)
        let input = TranscribedWord(text: "Closing.", start: Time(seconds: 4.4), duration: Time(seconds: 0.6))
        let words = SpeechPass.recovered([(attempts[0], [input])], retaining: [], duration: chunk.range.duration)
        XCTAssertTrue(words.isEmpty, "Do not insert an answer that is mostly outside the recording")
        let heard = TranscribedWord(text: "Closing.", start: Time(seconds: 4.4), duration: Time(seconds: 0.3))
        let clipped = SpeechPass.recovered([(attempts[0], [heard])], retaining: [], duration: chunk.range.duration)
        XCTAssertEqual(SpeechPass.join([(chunk, clipped)]).last?.end, duration)
    }

    func testChangingFanAndRingingTapsDoNotTriggerQuietRetries() {
        var seed: UInt64 = 42
        func random() -> Double {
            seed = seed &* 6364136223846793005 &+ 1
            return Double(seed >> 32) / Double(UInt32.max)
        }
        var fan = [Float](repeating: 0, count: 96_000)
        var taps = fan
        var filtered = 0.0
        let gains = (0...30).map { _ in random() }
        for i in fan.indices {
            let n = i / 3200, fraction = Double(i % 3200) / 3200
            let db = (gains[n] + (gains[n + 1] - gains[n]) * fraction) * 25 - 25
            filtered = 0.94 * filtered + random() - 0.5
            fan[i] = Float(filtered * 0.0014 * pow(10, db / 20))
            taps[i] = Float(filtered * 0.00007)
        }
        for _ in 0..<40 {
            let start = Int(random() * 93_000)
            for j in 0..<2600 {
                let t = Double(j) / rate
                let ring = exp(-26 * t) * sin(2 * .pi * 340 * t)
                let noise = exp(-115 * t) * (random() - 0.5) * 6
                taps[start + j] += Float(0.001 * (ring + noise))
            }
        }
        for samples in [fan, taps] {
            let first = SpeechPresence.analyze(samples, sampleRate: rate)
            XCTAssertFalse(first.isSilent)
            XCTAssertFalse(first.mayHaveSpeech)
            XCTAssertNil(SpeechPass.recoveryAudio(samples, sampleRate: rate, firstPass: first, onDevice: true))
        }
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

    func testLoudOpeningDoesNotHideQuietClosingWordsInTheLastChunk() throws {
        let duration = Time(seconds: 13 * 400 + 15)
        let last = try XCTUnwrap(SpeechPass.chunks(for: duration).last)
        XCTAssertEqual(last.range.duration, Time(seconds: 15))
        let opening = TranscribedWord(text: "¡Hola!", start: .zero, duration: Time(seconds: 2))
        var samples = [Float](repeating: 0, count: 240_000)
        samples.replaceSubrange(0..<32_000, with: phrase(level: 0.15).prefix(32_000))
        samples.replaceSubrange(201_600..<240_000, with: phrase(level: 0.0025).prefix(38_400))
        let initial = SpeechPresence.analyze(samples, sampleRate: rate)
        XCTAssertTrue(initial.mayHaveSpeech)
        let local = SpeechPass.recoveryChunks(duration: last.range.duration, words: [opening],
                                              onDevice: true, firstPassMayHaveSpeech: initial.mayHaveSpeech)
        let tail = try XCTUnwrap(local.last)
        XCTAssertEqual(tail.range, TimeRange(start: Time(seconds: 11), duration: Time(seconds: 4)))
        let block = Array(samples.suffix(64_000))
        XCTAssertNil(SpeechPass.recoveryAudio(block, sampleRate: rate, firstPass: initial, onDevice: false))
        let retry = try XCTUnwrap(SpeechPass.recoveryAudio(block, sampleRate: rate, firstPass: initial, onDevice: true))
        XCTAssertTrue(retry.boosted)
        let closing = TranscribedWord(text: "再见", start: Time(seconds: 3.5), duration: Time(seconds: 0.5))
        let restored = SpeechPass.recovered([(tail, [closing])], retaining: [opening], duration: last.range.duration)
        let joined = SpeechPass.join([(last, restored)])
        XCTAssertEqual(joined.map(\.text), [opening.text, closing.text])
        XCTAssertEqual(joined.first?.start, last.range.start)
        XCTAssertEqual(joined.last?.end, duration)
        XCTAssertTrue(SpeechPass.recoveryChunks(duration: Time(seconds: 5), words: [],
                                                 onDevice: true, firstPassMayHaveSpeech: true).isEmpty)
    }

    func testQuietTailOfLongGapGetsContextWithoutCrossingRecognisedWords() throws {
        let duration = Time(seconds: 15)
        let opening = TranscribedWord(text: "Here.", start: .zero, duration: Time(seconds: 0.3))
        let closing = TranscribedWord(text: "End.", start: Time(seconds: 13.3), duration: Time(seconds: 0.5))
        let firstWords = [opening, closing]
        let standard = try XCTUnwrap(SpeechPass.recoveryChunks(duration: duration, words: firstWords).last)
        XCTAssertEqual(standard.range.duration, Time(seconds: 3))
        let local = SpeechPass.recoveryChunks(duration: duration, words: firstWords, onDevice: true, firstPassMayHaveSpeech: false)
        let tail = try XCTUnwrap(local.last)
        XCTAssertEqual(tail.range, TimeRange(start: Time(seconds: 9.3), end: closing.start))
        XCTAssertEqual(tail.owned, standard.owned)
        XCTAssertTrue(local.allSatisfy { $0.range.start >= opening.end && $0.range.end <= closing.start })

        var samples = [Float](repeating: 0, count: 240_000)
        samples.replaceSubrange(174_400..<212_800, with: phrase(level: 0.0025).prefix(38_400))
        for i in 212_800..<220_800 { samples[i] = Float(0.1 * sin(Double(i) * 0.2)) }
        let initial = SpeechPresence.analyze(samples, sampleRate: rate)
        XCTAssertFalse(initial.mayHaveSpeech)
        let block = Array(samples[148_800..<212_800])
        XCTAssertNil(SpeechPass.recoveryAudio(block, sampleRate: rate, firstPass: initial, onDevice: false))
        XCTAssertNil(SpeechPass.recoveryAudio(Array(block.suffix(48_000)), sampleRate: rate, firstPass: initial, onDevice: true))
        let retry = try XCTUnwrap(SpeechPass.recoveryAudio(block, sampleRate: rate, firstPass: initial, onDevice: true))
        XCTAssertTrue(retry.boosted)
        let answer = TranscribedWord(text: "Quiet.", start: Time(seconds: 2), duration: Time(seconds: 0.2))
        let restored = SpeechPass.recovered([(tail, [answer])], retaining: firstWords, duration: duration)
        XCTAssertEqual(restored.map(\.start), [opening.start, Time(seconds: 11.3), closing.start])
    }

    func testOverlapWordLeavesShortFinalRetryAndTimedReviewOnConfirmedMic() throws {
        let duration = Time(seconds: 56.67)
        let chunks = SpeechPass.chunks(for: duration)
        let previous = chunks[chunks.count - 2], last = try XCTUnwrap(chunks.last)
        let overlap = previous.range.end - last.range.start
        XCTAssertEqual(overlap, Time(seconds: 2))
        let prior = TranscribedWord(text: "Encore.", start: Time(seconds: 13.5), duration: Time(seconds: 0.4))
        let echoed = TranscribedWord(text: "Encore!", start: Time(seconds: 0.5), duration: Time(seconds: 0.4))
        let closing = TranscribedWord(text: "終わり", start: Time(seconds: 3.92), duration: Time(seconds: 0.4))
        var pass = SpeechPass()
        pass.receive([echoed])
        pass.receive([closing])

        // This recording has separate game and voice tracks. Only the voice
        // track contains a phrase beyond the previous request's end at 54 s.
        var p = Project(name: "Screen recording")
        var item = MediaItem(name: "Screen", kind: .audio, fileName: "capture.mov", duration: duration, hasAudio: true)
        item.audioStreams = [MediaAudioStream(index: 0, trackID: 11, name: "Game"),
                             MediaAudioStream(index: 1, trackID: 22, name: "Mic")]
        p.media = [item]
        _ = try p.insert(media: item.id, inTrack: p.audioTracks[0].id, at: .zero, streams: .separate)
        let chosen = try XCTUnwrap(p.transcribedClips().first { $0.clip.audioStreamIndex == 1 })
        let listening = p.captionListening(.tracks([chosen.trackID]))
        let other = try XCTUnwrap(p.transcribedClips().first { $0.clip.audioStreamIndex == 0 })
        XCTAssertEqual(listening.track(other.trackID)?.muted, true)
        XCTAssertEqual(listening.track(chosen.trackID)?.muted, false)
        let saved = TranscriptWord(text: "مرحبا", start: Time(seconds: 54.1), duration: Time(seconds: 0.4))
        let file = Transcript(mediaID: item.id, locale: "ar", words: [saved])
        let request = TranscriptRequest(source: item.id, locale: Locale(identifier: "ar"), localOnly: false,
                                        project: p, files: [item.id: file], streams: { _ in [1] })
        XCTAssertTrue(request.requiresDevice(item.id, currentPreference: false))
        let game = [Float](repeating: 0, count: 74_720)
        var mic = game
        mic.replaceSubrange(8_000..<14_400, with: phrase(level: 0.2).prefix(6_400))
        mic.replaceSubrange(33_600..<62_720, with: phrase(level: 0.15).prefix(29_120))
        mic.replaceSubrange(62_720..<69_120, with: phrase(level: 0.2).prefix(6_400))
        let first = SpeechPresence.analyze(mic, sampleRate: rate)
        let attempts = SpeechPass.recoveryChunks(duration: last.range.duration, words: pass.words, onDevice: true,
                                                 firstPassMayHaveSpeech: first.mayHaveSpeech,
                                                 finalChunk: true, leadingOverlap: overlap)
        let attempt = try XCTUnwrap(attempts.first)
        XCTAssertEqual(attempts.count, 1)
        XCTAssertEqual(attempt.range, TimeRange(start: echoed.end, end: closing.start))
        XCTAssertNil(SpeechPass.recoveryAudio(Array(game[14_400..<62_720]), sampleRate: rate,
                                              firstPass: first, onDevice: true))
        let retry = try XCTUnwrap(SpeechPass.recoveryAudio(Array(mic[14_400..<62_720]), sampleRate: rate,
                                                          firstPass: first, onDevice: true))
        XCTAssertFalse(retry.boosted)
        let span = TimeRange(start: last.range.start + attempt.range.start, duration: attempt.range.duration)
        let gaps = SpeechPass.possibleGaps(retry.samples, sampleRate: rate, window: span)
        var silentEdge = retry.samples
        let half = silentEdge.count / 2
        silentEdge.replaceSubrange(0..<half, with: repeatElement(Float.zero, count: half))
        let onlySpeech = TimeRange(start: span.start + span.duration.scaled(by: 0.5), end: span.end)
        XCTAssertEqual(SpeechPass.possibleGaps(silentEdge, sampleRate: rate, window: span), [onlySpeech])
        let partial = SpeechPass.join([(previous, [prior]), (last, pass.words)])
        let unresolved = SpeechPass.unresolvedGaps(gaps, after: partial)
        XCTAssertEqual(request.missedSavedWord(item.id, gaps: unresolved), saved.start)
        let edge = TranscribedWord(text: saved.text, start: saved.start, duration: saved.duration)
        XCTAssertFalse(SpeechPass.unresolvedGaps(gaps, after: [edge]).isEmpty)
        let reported = SpeechPass.listeningGaps([], earlier: unresolved, words: partial)
        XCTAssertFalse(SpeechPass.reviewGaps(reported, duration: duration).isEmpty)
        let answer = TranscribedWord(text: saved.text, start: Time(seconds: 1.58), duration: saved.duration)
        let local = SpeechPass.recovered([(attempt, [answer])], retaining: pass.words, duration: last.range.duration)
        let restored = SpeechPass.join([(previous, [prior]), (last, local)])
        XCTAssertEqual(restored.map(\.text), ["Encore.", saved.text, closing.text])
        XCTAssertEqual(restored.map(\.start), [52.5, 54.48, 55.92].map { Time(seconds: $0) })
        XCTAssertTrue(SpeechPass.unresolvedGaps(gaps, after: restored).isEmpty)
        for (device, final, amount) in [(false, false, overlap), (true, false, overlap), (true, true, Time.zero)] {
            XCTAssertTrue(SpeechPass.recoveryChunks(duration: last.range.duration, words: pass.words, onDevice: device,
                                                     finalChunk: final, leadingOverlap: amount).isEmpty)
        }
    }
}
