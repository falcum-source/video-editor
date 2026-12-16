#if compiler(>=6.2)
import AVFoundation
import CoreMedia
import EditorCore
import Foundation
import Speech

/// Only carry a negative availability check between retries. Never retain
/// analyzers, recorded files or model assets for the length of the timeline.
struct LocalSpeechRecovery {
    private var unavailable = false

    @available(iOS 26.0, *)
    mutating func shortFinal(_ duration: Time, last: Bool, onDevice: Bool, presence: SpeechPresence,
                             operation: () async throws -> [TranscribedWord]) async throws -> [TranscribedWord] {
        guard last, onDevice, duration >= Time(seconds: 2), duration <= Time(seconds: 6),
              presence.mayHaveSpeech, !presence.isSilent else { return [] }
        return try await tryInstalled(operation)
    }

    @available(iOS 26.0, *)
    mutating func tryInstalled(_ operation: () async throws -> [TranscribedWord]) async throws -> [TranscribedWord] {
        try Task.checkCancellation()
        guard !unavailable else { return [] }
        do {
            let words = try await operation()
            try Task.checkCancellation()
            return words
        } catch {
            try Task.checkCancellation()
            // Preserve the established local dictation retry. An absent
            // language or stalled analyzer need only be checked once.
            switch error {
            case InstalledSpeech.Issue.unavailable, TimelineTranscriber.Failure.timedOut:
                unavailable = true
            case is CancellationError: throw error
            default: break
            }
            return []
        }
    }
}

/// A single already-routed 16 kHz WAV. Runs only on an explicitly local
/// request after speech authorization. The caller owns fallback and cleanup.
@available(iOS 26, *)
enum InstalledSpeech {
    enum Issue: Error { case unavailable, missingTiming, noFinal }

    static func matches(_ locale: Locale, supported: Locale, installed: [Locale]) -> Bool {
        let key = locale.identifier(.bcp47)
        return supported.identifier(.bcp47) == key && installed.contains { $0.identifier(.bcp47) == key }
    }

    private static func module(for locale: Locale) async throws -> SpeechTranscriber {
        guard SpeechTranscriber.isAvailable, SFSpeechRecognizer.authorizationStatus() == .authorized,
              let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale),
              matches(locale, supported: supported, installed: await SpeechTranscriber.installedLocales) else { throw Issue.unavailable }
        try Task.checkCancellation()
        let module = SpeechTranscriber(locale: supported, transcriptionOptions: [],
                                       reportingOptions: [], attributeOptions: [.audioTimeRange, .transcriptionConfidence])
        guard await AssetInventory.status(forModules: [module]) == .installed else { throw Issue.unavailable }
        return module
    }

    static func recognize(_ url: URL, locale: Locale, duration: Time) async throws -> [TranscribedWord] {
        try Task.checkCancellation()
        guard duration > .zero, duration <= Time(seconds: 6) else { throw Issue.unavailable }
        let completion = RunningRecognition(timeout: .seconds(20))
        let answer = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { done in
                completion.start(done) {
                    let job = Task {
                        do {
                            try Task.checkCancellation()
                            let module = try await Self.module(for: locale)
                            try Task.checkCancellation()
                            let analyzer = SpeechAnalyzer(modules: [module])
                            let words = try await transcribe(url, duration: duration, analyzer: analyzer, module: module)
                            completion.finish(.success(words))
                        } catch { completion.finish(.failure(error)) }
                    }
                    return { job.cancel() }
                }
            }
        } onCancel: {
            completion.cancel()
        }
        try Task.checkCancellation()
        return answer
    }

    private static func transcribe(_ url: URL, duration: Time, analyzer: SpeechAnalyzer,
                                   module: SpeechTranscriber) async throws -> [TranscribedWord] {
        let stream = module.results
        let reader = Task {
            var words = [TranscribedWord]()
            for try await result in stream {
                try Task.checkCancellation()
                guard result.isFinal else { continue }
                try append(result.text, to: &words, duration: duration)
            }
            guard !words.isEmpty else { throw Issue.noFinal }
            return words
        }
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                let wav = try AVAudioFile(forReading: url)
                wav.framePosition = 0
                try await analyzer.start(inputAudioFile: wav, finishAfterFile: true)
                return try await reader.value
            } catch {
                reader.cancel()
                if !Task.isCancelled { await analyzer.cancelAndFinishNow() }
                throw error
            }
        } onCancel: {
            reader.cancel()
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    /// File-local only. The caller adds the chunk offset once in SpeechPass.join.
    static func append(_ text: AttributedString, to words: inout [TranscribedWord], duration: Time) throws {
        var prefix = ""
        var additions: [TranscribedWord] = []
        for run in text.runs {
            let token = String(text[run.range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
            if token.isEmpty { continue }
            if token.allSatisfy(\.isPunctuation) {
                if additions.isEmpty { prefix += token }
                else { additions[additions.count - 1].text += token }
                continue
            }
            guard !token.contains(where: \.isWhitespace), let range = run.audioTimeRange,
                  range.start.isNumeric, range.duration.isNumeric, range.end.isNumeric else {
                throw Issue.missingTiming
            }
            let start = Time(range.start), end = min(duration, Time(range.end))
            guard start >= (additions.last?.end ?? words.last?.end ?? .zero), end > start else { throw Issue.missingTiming }
            let confidence = run.transcriptionConfidence ?? 0
            additions.append(TranscribedWord(text: prefix + token, start: start, duration: end - start,
                                             confidence: confidence.isFinite ? min(1, max(0, confidence)) : 0))
            prefix = ""
        }
        guard prefix.isEmpty else { throw Issue.missingTiming }
        words.append(contentsOf: additions)
    }
}
#endif
