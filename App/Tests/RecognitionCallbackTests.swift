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
