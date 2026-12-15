import AVFoundation
import Combine
import EditorCore
import Foundation
import Speech

/// How far making captions has got, for the screens: observe `model.captionProgress`. Used from the main thread.
final class CaptionProgress: ObservableObject {
    /// 0…1 while captions are being made: the timeline's sound is cut into pieces, and each is mixed down and
    /// then listened to.
    @Published private(set) var fraction: Double = 0
    /// Captions are being made (from the permission question until they are on the timeline or it failed).
    @Published private(set) var isRunning = false

    /// The job going on, so it can be cancelled.
    private var job: Task<[TranscribedWord], Error>?
    /// Cancelled before its job had started (during the permission question).
    private(set) var isCancelled = false
    /// Which run a progress report belongs to: a late report from an earlier run is ignored.
    private var run = 0

    /// Starts a run; false when one is already going on.
    func begin() -> Bool {
        guard !isRunning else { return false }
        run += 1
        isCancelled = false
        fraction = 0
        isRunning = true
        return true
    }

    func attach(_ job: Task<[TranscribedWord], Error>) {
        self.job = job
        if isCancelled { job.cancel() }
    }

    /// A reporter that can be called from any thread; it only moves the bar forward.
    func reporter() -> (Double) -> Void {
        let run = self.run
        return { [weak self] value in
            DispatchQueue.main.async {
                guard let self, self.isRunning, self.run == run else { return }
                let next = min(1, max(self.fraction, value))
                if next != self.fraction { self.fraction = next }
            }
        }
    }

    func cancel() {
        guard isRunning else { return }
        isCancelled = true
        job?.cancel()
    }

    func end() {
        job = nil
        isRunning = false
        fraction = 0
    }
}

/// Listens to a timeline's sound with Apple's speech recogniser and gives back every word with its time on the
/// timeline. The sound is mixed down piece by piece (as the timeline plays it, volumes and fades included) into
/// temporary .m4a files. Cancel with the calling task.
/// A language the speech recogniser understands, for a language picker.
struct RecognitionLanguage: Identifiable, Hashable {
    /// The locale identifier ("en-US"), for `Locale(identifier:)`.
    let id: String
    /// Its name in the user's language ("English (United States)").
    let name: String
    /// Recognised on the device (private, no internet, no length limit). Otherwise Apple's servers are used.
    let onDevice: Bool

    var locale: Locale { Locale(identifier: id) }
}

enum TimelineTranscriber {
    enum Failure: LocalizedError {
        case notAllowed, unsupportedLanguage, unavailable, noSound, mixdownFailed, recognitionFailed, notOnDevice

        var errorDescription: String? {
            switch self {
            case .notAllowed:
                return "Destinova Studio can't use speech recognition. Turn it on in Settings, Privacy & Security, Speech Recognition."
            case .unsupportedLanguage: return "Speech recognition doesn't support this language."
            case .unavailable: return "Speech recognition isn't available right now. Check the internet connection and try again."
            case .noSound: return "There is no sound on the timeline to make captions from."
            case .mixdownFailed: return "Couldn't read the timeline's sound."
            case .recognitionFailed: return "Couldn't recognise the speech on the timeline."
            case .notOnDevice: return "This language can't be recognised on this device without the internet."
            }
        }
    }

    /// Every language the recogniser supports, by name, the user's own first. Makes a recogniser for each to ask
    /// whether it works on the device, so call it once for a picker, not on every redraw.
    static func languages() -> [RecognitionLanguage] {
        let current = Locale.current.identifier.replacingOccurrences(of: "_", with: "-")
        let list = SFSpeechRecognizer.supportedLocales().map { locale -> RecognitionLanguage in
            let id = locale.identifier.replacingOccurrences(of: "_", with: "-")
            let name = Locale.current.localizedString(forIdentifier: id) ?? id
            let onDevice = SFSpeechRecognizer(locale: locale)?.supportsOnDeviceRecognition ?? false
            return RecognitionLanguage(id: id, name: name, onDevice: onDevice)
        }
        return list.sorted { a, b in
            if (a.id == current) != (b.id == current) { return a.id == current }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    /// The supported language closest to a locale: itself, else the same language in another region ("nl-BE"
    /// when only "nl-NL" is there), else nil.
    static func closestLanguage(to locale: Locale) -> Locale? {
        let id = locale.identifier.replacingOccurrences(of: "_", with: "-")
        let supported = SFSpeechRecognizer.supportedLocales().map { $0.identifier.replacingOccurrences(of: "_", with: "-") }
        if supported.contains(id) { return Locale(identifier: id) }
        let base = id.split(separator: "-").first.map(String.init) ?? id
        return supported.sorted().first { $0.split(separator: "-").first.map(String.init) == base }
            .map { Locale(identifier: $0) }
    }

    /// Asks for speech recognition the first time. True when allowed.
    static func requestPermission() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return true
        case .notDetermined:
            return await withCheckedContinuation { done in
                SFSpeechRecognizer.requestAuthorization { done.resume(returning: $0 == .authorized) }
            }
        default: return false
        }
    }

    /// Recognition on the device has no length limit worth speaking of, but pieces still let the bar move. The
    /// server's limit is about a minute.
    static let onDevicePiece = Time(seconds: 120), serverPiece = Time(seconds: 55)
    static let overlap = Time(seconds: 2)

    /// With `onDeviceOnly`, a language that would need Apple's servers is refused (`notOnDevice`) rather than
    /// sending the sound off the device.
    static func transcribe(_ built: BuiltTimeline, locale: Locale, onDeviceOnly: Bool = false,
                           progress: @escaping (Double) -> Void) async throws -> [TranscribedWord] {
        guard built.composition.tracks.contains(where: { $0.mediaType == .audio }) else { throw Failure.noSound }
        guard let recognizer = SFSpeechRecognizer(locale: locale) ?? closestLanguage(to: locale).flatMap(SFSpeechRecognizer.init(locale:))
        else { throw Failure.unsupportedLanguage }
        if onDeviceOnly, !recognizer.supportsOnDeviceRecognition { throw Failure.notOnDevice }
        guard recognizer.isAvailable else { throw Failure.unavailable }
        // The recogniser's answers come on this queue, not the main one.
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        recognizer.queue = queue
        let onDevice = recognizer.supportsOnDeviceRecognition

        // A copy, so an edit made meanwhile can't change what is being mixed down.
        let asset = built.composition.copy() as? AVAsset ?? built.composition
        let chunks = Project.transcriptionChunks(duration: built.duration,
                                                 maxLength: onDevice ? onDevicePiece : serverPiece, overlap: overlap)
        let total = max(1, Double(chunks.reduce(Int64(0)) { $0 + $1.range.duration.flicks }))
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Captions-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        var pieces: [(chunk: TranscriptionChunk, words: [TranscribedWord])] = []
        var done = 0.0
        var lastError: Error?
        for (i, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            let share = Double(chunk.range.duration.flicks) / total
            let url = folder.appendingPathComponent("piece-\(i).m4a")
            // A quarter of a piece's share for mixing it down, the rest for listening to it.
            try await mixDown(asset, mix: built.audioMix, range: chunk.range, to: url) { progress(done + share * 0.25 * $0) }
            progress(done + share * 0.25)
            do {
                pieces.append((chunk: chunk, words: try await recognize(url, with: recognizer, onDevice: onDevice)))
            } catch {
                try Task.checkCancellation()
                // A piece with no speech in it ends with an error too: it just has no words.
                lastError = error
                pieces.append((chunk: chunk, words: []))
            }
            try? FileManager.default.removeItem(at: url)
            done += share
            progress(done)
        }
        let words = Project.mergeTranscriptions(pieces)
        if words.isEmpty, let lastError, !isNoSpeech(lastError) { throw lastError }
        return words
    }

    // MARK: Steps

    /// One stretch of the timeline's sound, mixed as it plays, into an .m4a file.
    private static func mixDown(_ asset: AVAsset, mix: AVAudioMix, range: TimeRange, to url: URL,
                                progress: @escaping (Double) -> Void) async throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw Failure.mixdownFailed
        }
        session.outputURL = url
        session.outputFileType = .m4a
        session.timeRange = range.cm
        session.audioMix = mix
        try? FileManager.default.removeItem(at: url)

        let poll = Task {
            while !Task.isCancelled {
                progress(Double(session.progress))
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        defer { poll.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                session.exportAsynchronously { done.resume() }
            }
        } onCancel: {
            session.cancelExport()
        }
        switch session.status {
        case .completed: return
        case .cancelled: throw CancellationError()
        default:
            try Task.checkCancellation()
            throw session.error ?? Failure.mixdownFailed
        }
    }

    /// Every word heard in a sound file, timed from the file's start.
    private static func recognize(_ url: URL, with recognizer: SFSpeechRecognizer,
                                  onDevice: Bool) async throws -> [TranscribedWord] {
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = false
        request.requiresOnDeviceRecognition = onDevice
        request.addsPunctuation = true
        request.taskHint = .dictation
        let running = RunningRecognition()
        let transcription = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<SFTranscription, Error>) in
                running.start(done) {
                    recognizer.recognitionTask(with: request) { result, error in
                        if let result, result.isFinal {
                            running.finish(.success(result.bestTranscription))
                        } else if let error {
                            running.finish(.failure(error))
                        }
                    }
                }
            }
        } onCancel: {
            running.cancel()
        }
        try Task.checkCancellation()
        return words(in: transcription)
    }

    /// The recogniser's segments as words. Each takes its text from the punctuated transcription up to the next
    /// segment, so the punctuation added there (which marks where sentences end) is kept.
    static func words(in transcription: SFTranscription) -> [TranscribedWord] {
        let full = transcription.formattedString as NSString
        let segments = transcription.segments
        return segments.enumerated().map { i, segment in
            let from = segment.substringRange.location
            let to = i + 1 < segments.count ? segments[i + 1].substringRange.location : full.length
            var text = segment.substring
            if from != NSNotFound, to != NSNotFound, from <= to, to <= full.length {
                let spoken = full.substring(with: NSRange(location: from, length: to - from))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !spoken.isEmpty { text = spoken }
            }
            return TranscribedWord(text: text, start: Time(seconds: segment.timestamp),
                                   duration: Time(seconds: segment.duration), confidence: Double(segment.confidence))
        }
    }

    /// The recogniser's "no speech detected" (it reports silence as an error).
    private static func isNoSpeech(_ error: Error) -> Bool {
        let e = error as NSError
        return e.domain == "kAFAssistantErrorDomain" && (e.code == 1110 || e.code == 203)
    }
}

/// A recognition task that may be cancelled from another thread before or after it exists. Its answer is passed
/// on once: cancelling answers at once, even if the recogniser never calls back.
private final class RunningRecognition {
    private let lock = NSLock()
    private var task: SFSpeechRecognitionTask?
    private var waiting: CheckedContinuation<SFTranscription, Error>?
    private var cancelled = false

    func start(_ continuation: CheckedContinuation<SFTranscription, Error>, _ make: () -> SFSpeechRecognitionTask) {
        lock.lock()
        let cancelledAlready = cancelled
        if !cancelledAlready { waiting = continuation }
        lock.unlock()
        if cancelledAlready { continuation.resume(throwing: CancellationError()); return }
        let made = make()
        lock.lock()
        task = made
        let cancelNow = cancelled
        lock.unlock()
        if cancelNow { made.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
        finish(.failure(CancellationError()))
    }

    func finish(_ answer: Result<SFTranscription, Error>) {
        lock.lock()
        let continuation = waiting
        waiting = nil
        lock.unlock()
        continuation?.resume(with: answer)
    }
}
