import EditorCore
import XCTest
@testable import Editor

final class RecognitionCallbackTests: XCTestCase {
    private func word(_ text: String, _ seconds: Double, _ length: Double = 0.1) -> TranscribedWord {
        TranscribedWord(text: text, start: Time(seconds: seconds), duration: Time(seconds: length), confidence: 0.91)
    }

    private func recognize(_ running: RunningRecognition, start: () -> () -> Void) async throws -> [TranscribedWord] {
        try await withCheckedThrowingContinuation { running.start($0, start) }
    }

    func testFinalRetainsCompletedRepeatsAndTrimsOnlyTinyEdgeOverlapAcross56Seconds() async throws {
        let chunks = SpeechPass.chunks(for: Time(seconds: 56))
        var pieces: [(TranscriptionChunk, [TranscribedWord])] = []
        for chunk in chunks {
            let pass = RunningRecognition()
            let answer = try await recognize(pass) {
                pass.receive([word("no", 2.1), word("no", 2.22)], final: false)
                pass.receive([word("no!", 2.34)], final: false)
                pass.receive([word("then", 2.6, 0.42)], final: false)
                pass.receive([word("stop.", 3, 0.34)], final: true)
                pass.receive([word("stale", 0)], final: true)
                return { XCTFail("Final result was cancelled") }
            }
            XCTAssertEqual(answer.map(\.text), ["no", "no", "no!", "then", "stop."])
            XCTAssertEqual(answer.dropLast().last?.end, answer.last?.start)
            pieces.append((chunk, answer))
        }
        let joined = SpeechPass.join(pieces)
        XCTAssertEqual(joined.count, 25)
        XCTAssertEqual(joined.last?.start, Time(seconds: 55))
    }

    func testRevisionsStillReplaceUntimedSameTokenOrSubstantialOverlap() {
        var pass = SpeechPass()
        pass.receive([word("Hi", 0, 0)])
        pass.receive([word("hi.", 0.2)])
        pass.receive([word("a", 0.4, 0.31)])
        pass.receive([word("the", 0.55, 0.21)])
        pass.receive([word("the.", 0.74)])
        XCTAssertEqual(pass.words.map(\.text), ["hi.", "the."])
    }

    func testContinuousSpeechAcrossRequestsCanBeRecoveredBeforeEachFinalWord() {
        let chunks = SpeechPass.chunks(for: Time(seconds: 56))
        let expected = (0..<112).map { word("word\($0)", Double($0) * 0.5, 0.5) }
        let pieces = chunks.map { chunk -> (TranscriptionChunk, [TranscribedWord]) in
            let heard = expected.filter { chunk.range.contains($0.start) }.map {
                word($0.text, ($0.start - chunk.range.start).seconds, 0.5)
            }
            let final = Array(heard.suffix(1))
            let attempts = SpeechPass.recoveryChunks(duration: chunk.range.duration, words: final,
                                                    onDevice: true, finalChunk: chunk == chunks.last)
            let retries = attempts.map { retry -> (TranscriptionChunk, [TranscribedWord]) in
                (retry, heard.filter { retry.range.contains($0.start) }.map {
                    word($0.text, ($0.start - retry.range.start).seconds, 0.5)
                })
            }
            return (chunk, SpeechPass.recovered(retries, retaining: final, duration: chunk.range.duration))
        }
        XCTAssertEqual(SpeechPass.join(pieces), expected)
    }

    func testMissingFinalDoesNotPublishPartialsOrAcceptResultDuringStop() async {
        let running = RunningRecognition(timeout: .milliseconds(40))
        let stopped = expectation(description: "stop stalled speech")
        stopped.assertForOverFulfill = true
        do {
            _ = try await recognize(running) {
                running.receive([word("partial", 0.1)], final: false)
                return {
                    running.receive([], final: true)
                    stopped.fulfill()
                }
            }
            XCTFail("Promoted unfinished words")
        } catch TimelineTranscriber.Failure.timedOut {
        } catch { XCTFail("Unexpected error \(error)") }
        running.cancel()
        await fulfillment(of: [stopped], timeout: 1)
    }

    func testCancellationBeforeAndDuringRegistrationStopsExactlyOnce() async {
        for before in [false, true] {
            let running = RunningRecognition()
            if before { running.cancel() }
            var starts = 0, stops = 0
            do {
                _ = try await recognize(running) {
                    starts += 1
                    running.cancel()
                    return { stops += 1 }
                }
                XCTFail("Returned words after cancellation")
            } catch is CancellationError {
            } catch { XCTFail("Unexpected error \(error)") }
            running.cancel()
            XCTAssertEqual(starts, before ? 0 : 1)
            XCTAssertEqual(stops, starts)
        }
    }

    func testProvisionalPlaceholderCannotResetEarlierPhrasesOrPublishInventedWords() async throws {
        let run = RunningRecognition()
        let first = [word("Salut", 0.6, 0.4), word("早安", 1.3, 0.5)]
        let answer = try await recognize(run) {
            run.receive(first, final: false)
            run.receive([word("placeholder", 0, 0)], final: false)
            run.receive([word("placeholder", 0, 0), word("مرحبا", 6)], final: false)
            run.receive([word("End.", 14.4)], final: true)
            return {}
        }
        XCTAssertEqual(answer, first + [word("مرحبا", 6), word("End.", 14.4)])
        // A timed phrase starting exactly at zero remains a valid revision.
        let reset = RunningRecognition()
        let replacement = try await recognize(reset) {
            reset.receive(first, final: false)
            reset.receive([word("New", 0, 0.2)], final: true)
            return {}
        }
        XCTAssertEqual(replacement, [word("New", 0, 0.2)])
    }

    func testBlankFinalKeepsOnlyDistinctTimedDraftsForReviewAfterJoining() async throws {
        let run = RunningRecognition()
        let draft = [word("Welcome", 0.6, 0.35), word("End", 13.2, 0.4)]
        var evidence: [TranscribedWord] = []
        do {
            _ = try await recognize(run) {
                run.receive(draft, final: false)
                run.receive([], final: true)
                run.receive([word("late", 0.1)], final: true)
                return {}
            }
            XCTFail("An empty final cannot confirm provisional words")
        } catch let partial as RunningRecognition.BlankFinal {
            evidence = partial.words
        }
        XCTAssertEqual(evidence, draft)
        let duration = Time(seconds: 56)
        let chunks = SpeechPass.chunks(for: duration)
        let confirmed = SpeechPass.join([(chunks[1], [word("Fin.", 0.2, 0.4)])])
        let merged = SpeechPass.reviewed(confirmed: confirmed, provisional: [(chunks[0], evidence)], duration: duration)
        XCTAssertEqual(merged.words, [draft[0]] + confirmed)
        XCTAssertEqual(merged.review, [TimeRange(start: draft[0].start, duration: draft[0].duration)])
        // A later request can recover all the words. A draft sharing even a
        // brief edge, an untimed or weak word and out-of-window words cannot be added.
        let weak = TranscribedWord(text: "guess", start: Time(seconds: 5), duration: Time(seconds: 1), confidence: 0.01)
        let invalid = [word("untimed", 0, 0), word("edge", 0.4, 0.21), draft[0], weak, draft[1], word("late", 14.9, 0.2)]
        let resolved = SpeechPass.reviewed(confirmed: merged.words, provisional: [(chunks[0], invalid)], duration: duration)
        XCTAssertEqual(resolved.words, merged.words)
        XCTAssertTrue(resolved.review.isEmpty)
    }

    func testWithdrawnRetryUsesBothOffsetsButCannotOverrideLaterConfirmedWords() async throws {
        for seconds in [56.0, 316.0] {
            let duration = Time(seconds: seconds)
            let chunks = SpeechPass.chunks(for: duration)
            let primary = chunks[chunks.count - 2]
            let attempts = SpeechPass.recoveryChunks(duration: primary.range.duration, words: [], onDevice: true)
            let retry = try XCTUnwrap(attempts.last)
            XCTAssertGreaterThan(retry.range.start, .zero)
            let run = RunningRecognition()
            let blank: RunningRecognition.BlankFinal
            do {
                _ = try await recognize(run) {
                    run.receive([word("Bonjour.", 0.2), word("مرحبا!", 0.8), word("再见", 3.2),
                                 word("outside", 4.99, 0.5)], final: false)
                    run.receive([], final: true)
                    run.receive([word("stale", 0.1)], final: true)
                    return {}
                }
                return XCTFail("A retry draft was promoted to a final answer")
            } catch let withdrawn as RunningRecognition.BlankFinal { blank = withdrawn }
            let draft = blank.draft(in: retry, offset: primary.range.start)
            let base = primary.range.start + retry.range.start
            XCTAssertEqual(draft.chunk.range.start, base)
            XCTAssertEqual(draft.chunk.owned.start, primary.range.start + retry.owned.start)
            let final = try XCTUnwrap(chunks.last)
            let lastWords = [word("晚安", 0.2), word("Final.", 3.7, 0.3)]
            let confirmed = SpeechPass.join([(final, lastWords)])
            // The next successful request owns the overlapping answer. An
            // older draft for this stretch must not duplicate the short retry.
            let earlier = RunningRecognition.BlankFinal(words: [word("Bonjour.", retry.range.start.seconds + 0.2)])
            let result = SpeechPass.reviewed(confirmed: confirmed, provisional: [earlier.draft(in: primary), draft],
                                             duration: duration)
            XCTAssertEqual(result.words.map(\.text), ["Bonjour.", "مرحبا!", "晚安", "Final."])
            XCTAssertEqual(result.words.first?.start, base + Time(seconds: 0.2))
            XCTAssertEqual(result.words.last?.end, duration)
            XCTAssertEqual(result.review.map(\.start), [base + Time(seconds: 0.2), base + Time(seconds: 0.8)])
            XCTAssertFalse(result.review.contains { $0.contains(confirmed[0].start) })
        }
    }

    func testProvisionalReviewGroupsRapidSpeechButNeverCrossesConfirmedReplies() throws {
        let duration = Time(seconds: 15)
        let chunk = try XCTUnwrap(SpeechPass.chunks(for: duration).first)
        let draft = (0..<60).map { word("Syllable", Double($0) * 0.25, 0.2) }
        let reply = word("No", 0.72, 0.02)
        let result = SpeechPass.reviewed(confirmed: [reply], provisional: [(chunk, draft)], duration: duration)
        XCTAssertEqual(result.words.count, 61)
        XCTAssertEqual(result.review.count, 4)
        XCTAssertTrue(result.review.allSatisfy { $0.duration <= Time(seconds: 6) && !$0.contains(reply.start) })
        XCTAssertTrue(draft.allSatisfy { word in result.review.contains { $0.contains(word.start) } })
    }

    func testBlankFinalAfterOnlyPlaceholdersCanReceiveLocalRecovery() async throws {
        let run = RunningRecognition()
        let answer = try await recognize(run) {
            run.receive([word("untimed", 0, 0)], final: false)
            run.receive([], final: true)
            return {}
        }
        XCTAssertTrue(answer.isEmpty)
    }

    func testNoSpeechAfterPartialCannotCompleteAsEmptySuccess() async {
        let running = RunningRecognition()
        do {
            _ = try await recognize(running) {
                running.receive([word("unfinished", 0.1)], final: false)
                running.finish(.failure(NSError(domain: "kAFAssistantErrorDomain", code: 1110)))
                return {}
            }
            XCTFail("Promoted partial words")
        } catch TimelineTranscriber.Failure.recognitionFailed {
        } catch { XCTFail("Unexpected error \(error)") }
    }
}
