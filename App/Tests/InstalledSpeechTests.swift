#if compiler(>=6.2)
import CoreMedia
import EditorCore
import Foundation
import Speech
import XCTest
@testable import Editor

/// Synthetic attributes and injected outcomes only. No model or microphone.
final class InstalledSpeechTests: XCTestCase {
    @available(iOS 26.0, *)
    private func timed(_ text: String, _ start: Double, _ duration: Double) -> AttributedString {
        var value = AttributedString(text)
        value.audioTimeRange = CMTimeRange(start: Time(seconds: start).cm, duration: Time(seconds: duration).cm)
        value.transcriptionConfidence = 0.95
        return value
    }

    func testOnlyExactInstalledLocaleCanRecover() throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("Requires iOS 26 speech attributes") }
        let requested = Locale(identifier: "fr-CA")
        let local = Locale(identifier: "fr_CA")
        let other = Locale(identifier: "fr-FR")
        XCTAssertTrue(InstalledSpeech.matches(requested, supported: local, installed: [other, local]))
        XCTAssertFalse(InstalledSpeech.matches(requested, supported: other, installed: [local]))
        XCTAssertFalse(InstalledSpeech.matches(requested, supported: local, installed: [other]))
        XCTAssertFalse(InstalledSpeech.matches(requested, supported: local, installed: []))
    }

    func testEmptyLastRequestReusesItsLocalFileOnlyWhenAnotherEngineCanHelp() async throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("Requires iOS 26 speech attributes") }
        let duration = Time(seconds: 56)
        let chunks = SpeechPass.chunks(for: duration)
        let last = try XCTUnwrap(chunks.last)
        XCTAssertTrue(SpeechPass.recoveryChunks(duration: last.range.duration, words: [], onDevice: true,
                                                 finalChunk: true).isEmpty)
        let presence = SpeechPresence(loudestDB: -15, activeSeconds: 2, speechLikeSeconds: 1.4, seconds: 4)
        var route = LocalSpeechRecovery()
        var requests = 0
        for (seconds, closing, local, speech) in [(4.0, false, true, presence), (4, true, false, presence),
                                                  (4, true, true, SpeechPresence()), (7, true, true, presence),
                                                  (1.5, true, true, presence)] {
            let none = try await route.shortFinal(Time(seconds: seconds), last: closing, onDevice: local, presence: speech) {
                requests += 1
                return []
            }
            XCTAssertTrue(none.isEmpty)
        }
        XCTAssertEqual(requests, 0)
        let answer = try await route.shortFinal(last.range.duration, last: true, onDevice: true, presence: presence) {
            requests += 1
            var words: [TranscribedWord] = []
            try InstalledSpeech.append(self.timed("Oui", 0.5, 0.4), to: &words, duration: last.range.duration)
            try InstalledSpeech.append(self.timed("हाँ", 3.1, 0.4), to: &words, duration: last.range.duration)
            return words
        }
        let prior = TranscribedWord(text: "Oui", start: Time(seconds: 13.5), duration: Time(seconds: 0.4))
        let joined = SpeechPass.join([(chunks[chunks.count - 2], [prior]), (last, answer)])
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(joined.map(\.text), ["Oui", "हाँ"])
        XCTAssertEqual(joined.map(\.start), [Time(seconds: 52.5), Time(seconds: 55.1)])
    }

    func testShortFinalGapKeepsLocalTimesUntilJoined() throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("Requires iOS 26 speech attributes") }
        let duration = Time(seconds: 56)
        let chunk = try XCTUnwrap(SpeechPass.chunks(for: duration).last)
        let closing = TranscribedWord(text: "End.", start: Time(seconds: 3.5), duration: Time(seconds: 0.5))
        let attempt = try XCTUnwrap(SpeechPass.recoveryChunks(duration: chunk.range.duration, words: [closing],
                                                             onDevice: true, finalChunk: true).first)
        var result: [TranscribedWord] = []
        let phrase = AttributedString("“") + timed(" مرحبا", 2.1, 0.6) + AttributedString("!”")
        try InstalledSpeech.append(phrase, to: &result, duration: attempt.range.duration)
        try InstalledSpeech.append(timed("你好", 3, 0.51), to: &result, duration: attempt.range.duration)
        let heard = SpeechPass.recovered([(attempt, result)], retaining: [closing], duration: chunk.range.duration)
        let joined = SpeechPass.join([(chunk, heard)])
        XCTAssertEqual(joined.map(\.text), ["“مرحبا!”", "你好", "End."])
        XCTAssertEqual(joined.map(\.start), [54.1, 55, 55.5].map { Time(seconds: $0) })
        XCTAssertEqual(joined.first?.confidence, 0.95)
        XCTAssertEqual(joined.dropLast().last?.end, Time(seconds: 55.5))
        XCTAssertEqual(joined.last?.end, duration)
    }

    func testUnusableTimingsDiscardTheWholeAnswer() async throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("Requires iOS 26 speech attributes") }
        var route = LocalSpeechRecovery()
        for invalid in [AttributedString(" missing"), timed("two words", 1, 1), timed("overlap", 0.3, 0.5),
                        timed("outside", 6, 0.1), timed("zero", 4, 0)] {
            let answer = try await route.tryInstalled {
                var words: [TranscribedWord] = []
                try InstalledSpeech.append(self.timed("first", 0, 0.5) + invalid, to: &words, duration: Time(seconds: 6))
                return words
            }
            XCTAssertTrue(answer.isEmpty)
        }
        let expected = TranscribedWord(text: "Local", start: .zero, duration: Time(seconds: 1))
        let later = try await route.tryInstalled { [expected] }
        XCTAssertEqual(later, [expected])
    }

    func testUnavailableOrStalledModelIsCheckedOnceAndCancellationNeverRetries() async throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("Requires iOS 26 speech attributes") }
        let errors: [Error] = [InstalledSpeech.Issue.unavailable, TimelineTranscriber.Failure.timedOut]
        for error in errors {
            var route = LocalSpeechRecovery()
            var requests = 0
            for _ in 0..<3 {
                let answer = try await route.tryInstalled { requests += 1; throw error }
                XCTAssertTrue(answer.isEmpty)
            }
            XCTAssertEqual(requests, 1)
        }

        let pending = Task {
            var route = LocalSpeechRecovery()
            return try await route.tryInstalled {
                withUnsafeCurrentTask { $0?.cancel() }
                return [TranscribedWord(text: "Late", start: .zero, duration: Time(seconds: 0.3))]
            }
        }
        do {
            _ = try await pending.value
            XCTFail("Cancelled request published a result")
        } catch is CancellationError {}
    }
}
#endif
