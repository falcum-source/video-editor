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
    @Published private(set) var isPlacing = false
    @Published private(set) var isFollowing = false
    @Published var isPreparingAudio = false
    @Published private(set) var listeningWindow: SpeechPass.Window?

    /// Keep only time ranges while the editor is open. A cancelled or duplicate
    /// retry leaves the earlier review available. An edit or sequence switch
    /// makes these positions stale, including on Undo.
    @Published private(set) var reviewGaps: [TimeRange] = []
    @Published private(set) var reviewDrafts: [CaptionDraft] = []
    @Published var draftWarning: String?
    var reviewCount: Int { reviewGaps.count + reviewDrafts.count }
    private var invalidateReview: AnyCancellable?

    func rememberGaps(_ ranges: [TimeRange], drafts: [CaptionDraft] = [], in model: EditorModel) {
        invalidateReview = nil
        reviewGaps = SpeechPass.reviewGaps(ranges, duration: model.project.duration)
        reviewDrafts = drafts
        guard reviewCount > 0 else { return }
        invalidateReview = model.editorTimelineChanges
            .merge(with: model.$timelinePath.dropFirst().map { _ in () })
            .prefix(1)
            .sink { [weak self] _ in
                self?.reviewGaps = []
                self?.reviewDrafts = []
            }
    }

    /// Dismiss only this reminder. Do not acknowledge any unconfirmed
    /// wording, change a transcript, or change the underlying timeline.
    func checkedGap(_ gap: TimeRange) {
        guard !isRunning, let i = reviewGaps.firstIndex(of: gap) else { return }
        reviewGaps.remove(at: i)
        if reviewCount == 0 { invalidateReview = nil }
    }

    /// Cancels the job going on.
    private var cancelJob: (() -> Void)?
    /// Cancelled before its job had started (during the permission question).
    private(set) var isCancelled = false
    /// Which run a progress report belongs to: a late report from an earlier run is ignored.
    private(set) var run = 0

    /// Starts a run; false when one is already going on.
    func begin() -> Bool {
        guard !isRunning else { return false }
        run += 1
        isCancelled = false
        fraction = 0
        isRunning = true
        return true
    }

    func attach<T>(_ job: Task<T, Error>, placing: Bool = false, following: Bool = false) {
        isPlacing = placing
        isFollowing = following
        listeningWindow = nil
        cancelJob = { job.cancel() }
        if isCancelled { job.cancel() }
    }

    /// A reporter that can be called from any thread; it only moves the bar forward.
    func reporter() -> @Sendable (Double) -> Void {
        let run = self.run
        return { [weak self] value in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isRunning, self.run == run else { return }
                let next = min(1, max(self.fraction, value))
                if next != self.fraction { self.fraction = next }
            }
        }
    }

    func windowReporter() -> (SpeechPass.Window) -> Void {
        let run = self.run
        return { [weak self] window in
            DispatchQueue.main.async {
                guard let self, self.isRunning, !self.isCancelled, !self.isPlacing, self.run == run else { return }
                self.listeningWindow = window
            }
        }
    }

    func cancel() {
        guard isRunning else { return }
        isCancelled = true
        cancelJob?()
    }

    func end() {
        cancelJob = nil
        listeningWindow = nil
        isPlacing = false
        isFollowing = false
        isPreparingAudio = false
        isRunning = false
        fraction = 0
    }
}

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

/// Shared by the language pickers and recognition started by a command.
/// Foundation infers default scripts even for bare language codes. Keep a
/// requested script or regional writing system (zh-TW), but leave "zh" open.
struct SpeechLocalePreference {
    private let key: String
    private let language: Locale.Language
    private let requestedScript: Locale.Script?

    init(_ id: String) {
        key = Self.key(id)
        language = Locale.Language(identifier: id)
        let specified = Locale.Language.Components(identifier: id)
        requestedScript = specified.script ?? (specified.region == nil ? nil : language.script)
    }

    private static func key(_ id: String) -> String {
        id.replacingOccurrences(of: "_", with: "-").lowercased()
    }

    /// Exact, matching region, then other compatible variants.
    func rank(_ id: String) -> Int? {
        if Self.key(id) == key { return 0 }
        let candidate = Locale.Language(identifier: id)
        guard let base = language.languageCode, candidate.languageCode == base,
              requestedScript == nil || candidate.script == requestedScript else { return nil }
        return language.region != nil && candidate.region == language.region ? 1 : 2
    }

    func candidates(_ supported: [Locale]) -> [Locale] {
        let preferred = ["en-gb", "en-us", "nl-nl", "fr-fr", "de-de", "es-es", "pt-pt", "it-it"]
        return supported.compactMap { locale -> (Locale, Int, Int, String)? in
            guard let priority = rank(locale.identifier) else { return nil }
            let id = Self.key(locale.identifier)
            return (locale, priority, preferred.firstIndex(of: id) ?? preferred.count, id)
        }.sorted { ($0.1, $0.2, $0.3) < ($1.1, $1.2, $1.3) }.map { $0.0 }
    }
}

/// Listens to a timeline's sound with Apple's speech recogniser and gives back every word with its time on the
/// timeline. The sound is mixed down piece by piece (as the timeline plays it, volumes and fades included) into
/// temporary WAV files, each checked for speech-like sound first (SpeechPresence.swift). Cancel with the calling
/// task.
enum TimelineTranscriber {
    enum Failure: LocalizedError {
        case notAllowed, unsupportedLanguage, unavailable, noSound, mixdownFailed, recognitionFailed, notOnDevice
        /// Everything listened to was silent (muted tracks, a muted clip, or nothing playing).
        case silent
        /// Sound that rises and falls like speech was heard, but the recogniser made out no words.
        case speechNotRecognized(language: String)
        /// The recogniser failed, with its reason.
        case recognitionFailedBecause(String)
        case timedOut
        /// The language can't be recognised on this device, and the recognition server couldn't be reached.
        case needsInternet(language: String)

        var errorDescription: String? {
            switch self {
            case .notAllowed:
                return "Destinova Studio can't use speech recognition. Turn it on in Settings, Privacy & Security, Speech Recognition."
            case .unsupportedLanguage: return "Speech recognition doesn't support this language."
            case .unavailable: return "Speech recognition isn't available right now. Check the internet connection and try again."
            case .noSound: return "There is no sound on the timeline to make captions from."
            case .mixdownFailed: return "Couldn't read the timeline's sound."
            case .recognitionFailed: return "Couldn't recognise the speech on the timeline."
            case .timedOut: return "Speech recognition didn't finish. Check the language and audio tracks, then try again."
            case .silent:
                return "Couldn't hear anything: the sound listened to is silent. Check that the voice's track and clip aren't muted, or pick the tracks to listen to."
            case .speechNotRecognized(let language):
                return "Something that sounds like speech was heard, but no \(language) words could be made out. Try listening only to the voice's track, turning the game sound down, or another language."
            case .recognitionFailedBecause(let reason):
                return "Speech recognition failed: \(reason)"
            case .needsInternet(let language):
                return "\(language) can't be recognised on this device without the internet. Connect to the internet and try again."
            case .notOnDevice: return "This language can't be recognised on this device without the internet."
            }
        }
    }

    /// What listening found, besides the words: for telling the user why there were none.
    struct Outcome {
        var words: [TranscribedWord]
        /// The speech check of everything mixed down (SpeechPresence.swift).
        var presence: SpeechPresence
        /// The language listened in (another region of the asked one when that one isn't offered).
        var locale: Locale
        var onDevice: Bool
        /// The recogniser's last real failure (not "no speech"), if any piece failed.
        var failure: Error?
        var possibleGaps: [TimeRange] = []
        var provisional: [TimeRange] = []
        var firstProvisional: Time? { provisional.first?.start }
        // A quiet retry is weaker evidence. Report an unresolved gap but leave
        // the choice to replace saved words to the quiet-gap review.
        var quietGaps: [TimeRange] = []
        var firstQuietGap: Time? { quietGaps.first?.start }
        var firstPossibleGap: Time? { [possibleGaps.first?.start, firstQuietGap, firstProvisional].compactMap { $0 }.min() }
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
        SpeechLocalePreference(locale.identifier).candidates(Array(SFSpeechRecognizer.supportedLocales())).first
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

    /// The recogniser for a language, and the language it is for: the one asked for where it is offered, else the
    /// same language in another region ("en-BE" isn't offered: British English is), nil when none is.
    static func makeRecognizer(for locale: Locale) -> (SFSpeechRecognizer, Locale)? {
        let preference = SpeechLocalePreference(locale.identifier)
        let offered = preference.candidates(Array(SFSpeechRecognizer.supportedLocales()))
        // Some unlisted regional aliases still work. Check the recognizer's
        // actual locale too, since the system can substitute another variant.
        for candidate in offered + [locale] {
            if let recognizer = SFSpeechRecognizer(locale: candidate),
               preference.rank(recognizer.locale.identifier) != nil {
                return (recognizer, recognizer.locale)
            }
        }
        return nil
    }

    /// The language's name for messages ("English (Belgium)").
    static func name(of locale: Locale) -> String {
        Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }

    /// With `onDeviceOnly`, a language that would need Apple's servers is refused (`notOnDevice`) rather than
    /// sending the sound off the device.
    static func transcribe(_ built: BuiltTimeline, locale: Locale, onDeviceOnly: Bool = false,
                           progress: @escaping (Double) -> Void) async throws -> [TranscribedWord] {
        let outcome = try await listen(built, locale: locale, onDeviceOnly: onDeviceOnly, progress: progress)
        if outcome.words.isEmpty, let failure = explain(outcome) { throw failure }
        return outcome.words
    }

    /// Why an outcome has no words, when it isn't simply that nobody spoke: everything silent, a recogniser that
    /// failed, or speech-like sound it couldn't make out. nil when there are words, or no sign of speech.
    static func explain(_ outcome: Outcome) -> Failure? {
        guard outcome.words.isEmpty else { return nil }
        if outcome.presence.seconds > 0, outcome.presence.isSilent { return .silent }
        if let failure = outcome.failure {
            let e = failure as NSError
            if isNetwork(e) {
                return outcome.onDevice ? .recognitionFailedBecause(e.localizedDescription) : .needsInternet(language: name(of: outcome.locale))
            }
            if let known = failure as? Failure { return known }
            return .recognitionFailedBecause(e.localizedDescription)
        }
        if outcome.presence.mayHaveSpeech || outcome.firstQuietGap != nil {
            return .speechNotRecognized(language: name(of: outcome.locale))
        }
        return nil
    }

    /// Listens to the timeline's sound piece by piece: mixed down as it plays, checked for speech-like sound (a
    /// silent piece isn't sent to the recogniser), then recognised. A piece the device's recogniser fails on is
    /// tried once more with Apple's server, unless `onDeviceOnly` (then a language that needs the server is refused
    /// with `notOnDevice`).
    static func listen(_ built: BuiltTimeline, locale: Locale, onDeviceOnly: Bool = false,
                       watchPrivacy: Bool = false, gameDialogue: Bool = false, detectMixedSpeakers: Bool = true,
                       onWindow: @escaping (SpeechPass.Window) -> Void = { _ in },
                       progress: @escaping (Double) -> Void) async throws -> Outcome {
        guard built.composition.tracks.contains(where: { $0.mediaType == .audio }) else { throw Failure.noSound }
        guard let found = makeRecognizer(for: locale) else { throw Failure.unsupportedLanguage }
        let recognizer = found.0, used = found.1
        let onDevice = recognizer.supportsOnDeviceRecognition
        // The shared setting may tighten while waiting for permission or processing earlier chunks.
        func requiresDevice() -> Bool {
            gameDialogue || onDeviceOnly || (watchPrivacy && CaptionSpeechPrivacy.localOnly())
        }
        if requiresDevice(), !onDevice { throw Failure.notOnDevice }
        // The temporary WAV may have just read a replacement at the same
        // path. Before any network request, recheck the sources that were
        // pinned when building this mix, then recheck consent after the hop.
        func verifyUpload() async throws {
            do { try await built.exportAudio?.verify() }
            catch {
                try Task.checkCancellation()
                throw CaptionAudioGuard.Changed()
            }
            try Task.checkCancellation()
            if requiresDevice() { throw Failure.notOnDevice }
        }
        guard recognizer.isAvailable else {
            throw onDevice ? Failure.unavailable : Failure.needsInternet(language: name(of: used))
        }
        // The recogniser's answers come on this queue, not the main one.
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        recognizer.queue = queue

        // A copy, so an edit made meanwhile can't change what is being mixed down.
        let asset = built.composition.copy() as? AVAsset ?? built.composition
        // A long request may return only the final utterance after pauses.
        let chunks = SpeechPass.chunks(for: built.duration)
        let total = max(1, Double(chunks.reduce(Int64(0)) { $0 + $1.range.duration.flicks }))
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Captions-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        var voices = GameDialogueVoices()
        var pieces: [(chunk: TranscriptionChunk, words: [TranscribedWord])] = []
        var provisional: [(chunk: TranscriptionChunk, words: [TranscribedWord])] = []
        var heard: [SpeechPresence] = []
        var gaps: [TimeRange] = []
        var quietGaps: [TimeRange] = []
        var budget = SpeechPass.RetryBudget()
        #if compiler(>=6.2)
        var localRecovery = LocalSpeechRecovery()
        #endif
        var done = 0.0
        for (i, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            onWindow(.init(range: chunk.range, checking: false))
            let share = Double(chunk.range.duration.flicks) / total
            let url = folder.appendingPathComponent("piece-\(i).wav")
            // A quarter of a piece's share for mixing it down, the rest for listening to it.
            let samples = try await mixDown(asset, mix: built.audioMix, range: chunk.range, to: url) {
                progress(done + share * 0.25 * $0)
            }
            progress(done + share * 0.25)
            let presence = SpeechPresence.analyze(samples, sampleRate: listenRate)
            heard.append(presence)
            if presence.isSilent {
                budget.observeSilence(presence)
                // Nothing to hear: not worth the recogniser's time (and it would only say "no speech").
                pieces.append((chunk: chunk, words: []))
            } else {
                if !onDevice { try await verifyUpload() }
                do {
                    pieces.append((chunk: chunk, words: try await recognize(url, with: recognizer, onDevice: onDevice)))
                } catch let blank as RunningRecognition.BlankFinal {
                    // A recognizer can withdraw all text on its final callback.
                    // Retry the missing speech locally first. Never upload it
                    // because of a blank result or let a draft override a final.
                    try Task.checkCancellation()
                    var draft = blank.draft(in: chunk)
                    if gameDialogue {
                        draft.words = GameDialogueSpeech.filter(draft.words, samples: samples, sampleRate: listenRate)
                    }
                    if !draft.words.isEmpty { provisional.append(draft) }
                    pieces.append((chunk, []))
                } catch Failure.timedOut {
                    // A missing callback is not a reason to upload the recording.
                    try Task.checkCancellation()
                    throw Failure.timedOut
                } catch {
                    try Task.checkCancellation()
                    var answer: [TranscribedWord] = []
                    var failure: Error? = isNoSpeech(error) ? nil : error
                    if onDevice, !requiresDevice(), failure != nil {
                        // The device's recogniser failed: Apple's server may do better (needs the internet).
                        try await verifyUpload()
                        if let again = try? await recognize(url, with: recognizer, onDevice: false) {
                            answer = again
                            failure = nil
                        }
                        try Task.checkCancellation()
                    }
                    // A piece with no speech in it ends with an error too: it just has no words.
                    // Never save a partially failed pass as a complete transcript.
                    if let failure {
                        let outcome = Outcome(words: [], presence: presence, locale: used,
                                              onDevice: onDevice, failure: failure)
                        throw explain(outcome) ?? Failure.recognitionFailed
                    }
                    pieces.append((chunk: chunk, words: answer))
                }
            }
            // Recovery reuses the already mixed PCM. Never send extra requests to a server.
            if presence.mayHaveSpeech || (onDevice && !presence.isSilent), let first = pieces.last?.words {
                if !first.isEmpty { budget.heardWords() }
                let overlap = i > 0 ? chunks[i - 1].range.end - chunk.range.start : .zero
                // Only the window immediately before the first new phrase
                // of the final request can qualify as a short reply.
                let closing = i == chunks.count - 1 ? first.first(where: { $0.start >= overlap })?.start : nil
                let attempts = SpeechPass.recoveryChunks(duration: chunk.range.duration, words: first,
                                                         onDevice: onDevice, firstPassMayHaveSpeech: presence.mayHaveSpeech,
                                                         finalChunk: i == chunks.count - 1, leadingOverlap: overlap)
                if presence.mayHaveSpeech && first.isEmpty && attempts.isEmpty {
                    // A short final chunk cannot be shortened again. Still protect
                    // any existing transcript when speech here was not recognised.
                    gaps += SpeechPass.possibleGaps(samples, sampleRate: listenRate, window: chunk.range)
                    #if compiler(>=6.2)
                    // No shorter dictation request is possible. An installed
                    // second engine can listen once to the same local WAV.
                    if #available(iOS 26.0, *), budget.canRetry {
                        pieces[i].words = try await localRecovery.shortFinal(
                            chunk.range.duration, last: i == chunks.count - 1,
                            onDevice: onDevice, presence: presence
                        ) {
                            onWindow(.init(range: chunk.range, checking: true))
                            return try await InstalledSpeech.recognize(url, locale: used, duration: chunk.range.duration)
                        }
                    }
                    #endif
                }
                var retries: [(chunk: TranscriptionChunk, words: [TranscribedWord])] = []
                for (index, attempt) in attempts.enumerated() {
                    try Task.checkCancellation()
                    let start = Int((attempt.range.start.seconds * listenRate).rounded())
                    let end = min(samples.count, Int((attempt.range.end.seconds * listenRate).rounded()))
                    guard start < end else { continue }
                    guard let audio = SpeechPass.recoveryAudio(Array(samples[start..<end]), sampleRate: listenRate,
                                                               firstPass: presence, onDevice: onDevice,
                                                               finalReply: attempt.range.end == closing) else { continue }
                    let window = TimeRange(start: chunk.range.start + attempt.range.start, duration: attempt.range.duration)
                    let possible = SpeechPass.possibleGaps(audio.samples, sampleRate: listenRate, window: window,
                                                           shortReply: audio.shortReply)
                    if audio.boosted { quietGaps += possible } else { gaps += possible }
                    // Bound extra work on music or game audio that resembles speech.
                    guard onDevice, budget.beginRetry() else { continue }
                    try Task.checkCancellation()
                    onWindow(.init(range: window, checking: true))
                    let retry = folder.appendingPathComponent("retry-\(i)-\(index).wav")
                    defer { try? FileManager.default.removeItem(at: retry) }
                    do {
                        try write(audio.samples, to: retry)
                        try Task.checkCancellation()
                        // Only these screened, already mixed gaps are eligible.
                        // Keep the same recording, language and local-only route.
                        var answer: [TranscribedWord] = []
                        #if compiler(>=6.2)
                        if #available(iOS 26.0, *) {
                            answer = try await localRecovery.tryInstalled {
                                try await InstalledSpeech.recognize(retry, locale: used, duration: attempt.range.duration)
                            }
                        }
                        #endif
                        if answer.isEmpty {
                            try Task.checkCancellation()
                            answer = try await recognize(retry, with: recognizer, onDevice: true)
                        }
                        if !answer.isEmpty { budget.heardWords() }
                        retries.append((attempt, answer))
                    } catch let blank as RunningRecognition.BlankFinal {
                        try Task.checkCancellation()
                        // A retry can also withdraw its final answer. Keep
                        // only draft evidence, never count it as a successful
                        // retry or let it hide a gap or a confirmed word.
                        var draft = blank.draft(in: attempt, offset: chunk.range.start)
                        if gameDialogue {
                            draft.words = GameDialogueSpeech.filter(draft.words, samples: audio.samples, sampleRate: listenRate)
                        }
                        if !draft.words.isEmpty { provisional.append(draft) }
                    } catch Failure.timedOut {
                        // Keep collecting review windows without repeatedly
                        // waiting for a stalled optional recognition service.
                        try Task.checkCancellation()
                        budget.timedOut()
                    } catch {
                        try Task.checkCancellation()
                        // The first pass completed. Preserve it and flag unresolved gaps below.
                    }
                }
                if !retries.isEmpty {
                    pieces[i].words = SpeechPass.recovered(retries, retaining: first, duration: chunk.range.duration)
                }
            }
            if gameDialogue {
                try Task.checkCancellation()
                pieces[i].words = GameDialogueSpeech.filter(pieces[i].words, samples: samples, sampleRate: listenRate)
                if detectMixedSpeakers {
                    try voices.observe(pieces[i].words, samples: samples, sampleRate: listenRate, offset: chunk.range.start)
                }
            }
            try? FileManager.default.removeItem(at: url)
            done += share
            progress(done)
        }
        try Task.checkCancellation()
        var confirmed = SpeechPass.join(pieces)
        // A provisional phrase can fill a quiet space for review. It cannot
        // supply a voice sample or change an identified speaker's colours.
        if gameDialogue && detectMixedSpeakers { confirmed = try voices.assigning(confirmed) }
        try Task.checkCancellation()
        let result = SpeechPass.reviewed(confirmed: confirmed, provisional: provisional, duration: built.duration)
        let unresolved = SpeechPass.unresolvedGaps(gaps, after: confirmed)
        let quiet = SpeechPass.unresolvedGaps(quietGaps, after: confirmed)
        try Task.checkCancellation()
        return Outcome(words: result.words, presence: SpeechPresence.combined(heard), locale: used,
                       onDevice: onDevice, failure: nil, possibleGaps: unresolved,
                       provisional: result.review, quietGaps: quiet)
    }

    // MARK: Steps

    /// The rate pieces are mixed down at: plenty for speech, and what recognisers work at.
    static let listenRate = 16_000.0

    /// One stretch of the timeline's sound, mixed as it plays (volumes, fades, effects, every audio track of the
    /// composition), as mono samples at `listenRate`, written to a WAV file for the recogniser. Gives the samples
    /// too, for the speech check. Read with AVAssetReader as export reads the sound, so the recogniser hears
    /// exactly what an export would have.
    private static func mixDown(_ asset: AVAsset, mix: AVAudioMix, range: TimeRange, to url: URL,
                                progress: @escaping (Double) -> Void) async throws -> [Float] {
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw Failure.noSound }
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { throw Failure.mixdownFailed }
        reader.timeRange = range.cm
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: listenRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.audioMix = mix
        // Speed changes keep the voice's pitch, as in the preview.
        output.audioTimePitchAlgorithm = .spectral
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure.mixdownFailed }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure.mixdownFailed }
        let count = max(1, Int((range.duration.seconds * listenRate).rounded(.up)))
        var samples = [Float](repeating: 0, count: count)
        var block: [Float] = []
        var reported = 0
        while let buffer = output.copyNextSampleBuffer() {
            if Task.isCancelled {
                reader.cancelReading()
                throw CancellationError()
            }
            guard CMSampleBufferGetNumSamples(buffer) > 0 else { continue }
            let stamp = CMSampleBufferGetPresentationTimeStamp(buffer)
            guard stamp.isNumeric, SampleBufferPCM.floats(buffer, into: &block) else {
                reader.cancelReading()
                throw Failure.mixdownFailed
            }
            // A gap before a clip is silence. Appending buffers would move speech earlier.
            let offset = Int(((Time(stamp) - range.start).seconds * listenRate).rounded())
            SpeakerReadWindow.place(block, at: offset, into: &samples)
            let end = min(offset + block.count, count)
            if end - reported >= 4096 {
                reported = end
                progress(Double(end) / Double(count))
            }
        }
        guard reader.status == .completed else {
            try Task.checkCancellation()
            throw reader.error ?? Failure.mixdownFailed
        }
        try write(samples, to: url)
        return samples
    }

    /// Mono samples at `listenRate` as a 16-bit WAV file (closed when this returns).
    private static func write(_ samples: [Float], to url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: listenRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard !samples.isEmpty else { return }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: listenRate, channels: 1, interleaved: false),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = pcm.floatChannelData?[0] else { throw Failure.mixdownFailed }
        pcm.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress { channel.update(from: base, count: samples.count) }
        }
        try file.write(from: pcm)
    }

    /// Every word heard in a sound file, timed from the file's start.
    private static func recognize(_ url: URL, with recognizer: SFSpeechRecognizer,
                                  onDevice: Bool) async throws -> [TranscribedWord] {
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = onDevice
        request.addsPunctuation = true
        request.taskHint = .dictation
        let running = RunningRecognition()
        let recognized = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<[TranscribedWord], Error>) in
                running.start(done) {
                    let task = recognizer.recognitionTask(with: request) { result, error in
                        if let result {
                            running.receive(words(in: result.bestTranscription), final: result.isFinal)
                            if result.isFinal { return }
                        }
                        if let error {
                            running.finish(.failure(error))
                        }
                    }
                    return { task.cancel() }
                }
            }
        } onCancel: {
            running.cancel()
        }
        try Task.checkCancellation()
        return recognized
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
    static func isNoSpeech(_ error: Error) -> Bool {
        let e = error as NSError
        return e.domain == "kAFAssistantErrorDomain" && e.code == 1110
    }

    /// The recogniser couldn't reach Apple's server (a URL error, or one underneath its own).
    static func isNetwork(_ e: NSError) -> Bool {
        if e.domain == NSURLErrorDomain { return true }
        return (e.userInfo[NSUnderlyingErrorKey] as? NSError)?.domain == NSURLErrorDomain
    }
}

/// A recognition task that may be cancelled from another thread before or after it exists. Its answer is passed
/// on once: cancelling answers at once, even if the recogniser never calls back.
final class RunningRecognition {
    private let lock = NSLock()
    private let timeout: Duration
    private var timer: Task<Void, Never>?
    private var stop: (() -> Void)?
    private var waiting: CheckedContinuation<[TranscribedWord], Error>?
    private var stopped = false
    private var pass = SpeechPass()

    // Each request has at most 15 seconds of audio. Partial results do not
    // extend this deadline and must never become a successful transcript.
    init(timeout: Duration = .seconds(90)) {
        self.timeout = timeout
    }

    struct BlankFinal: Error {
        let words: [TranscribedWord]

        /// A retry's WAV and its word times are relative to the missing
        /// window. Shift only that window into the recording. The join adds
        /// its start to each word once, after checking the local bounds.
        func draft(in request: TranscriptionChunk, offset: Time = .zero)
            -> (chunk: TranscriptionChunk, words: [TranscribedWord]) {
            var chunk = request
            chunk.range.start += offset
            chunk.owned.start += offset
            return (chunk, words)
        }
    }

    func receive(_ words: [TranscribedWord], final: Bool) {
        lock.lock()
        guard waiting != nil else { lock.unlock(); return }
        if final, words.isEmpty, !pass.words.isEmpty {
            let draft = pass.words
            lock.unlock()
            finish(.failure(BlankFinal(words: draft)))
            return
        }
        // Untimed provisional tokens can appear after an utterance
        // reset. A spurious start of zero erases every prior phrase.
        if !final, words.contains(where: { $0.start == .zero && $0.duration == .zero }) {
            pass.receive(words.filter { $0.start != .zero || $0.duration != .zero })
        } else {
            pass.receive(words)
        }
        let answer = pass.words
        lock.unlock()
        if final { finish(.success(answer)) }
    }

    func start(_ continuation: CheckedContinuation<[TranscribedWord], Error>, _ make: () -> () -> Void) {
        lock.lock()
        guard !stopped else {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        waiting = continuation
        timer = Task { [weak self, timeout] in
            do { try await Task.sleep(for: timeout) } catch { return }
            self?.finish(.failure(TimelineTranscriber.Failure.timedOut), stopping: true)
        }
        lock.unlock()
        let cancelTask = make()
        lock.lock()
        if waiting != nil { stop = cancelTask }
        let cancelNow = stopped
        lock.unlock()
        if cancelNow { cancelTask() }
    }

    func cancel() {
        finish(.failure(CancellationError()), stopping: true)
    }

    func finish(_ answer: Result<[TranscribedWord], Error>, stopping: Bool = false) {
        lock.lock()
        if stopping { stopped = true }
        let response: Result<[TranscribedWord], Error>
        if case .failure(let error) = answer, TimelineTranscriber.isNoSpeech(error), !pass.words.isEmpty {
            response = .failure(TimelineTranscriber.Failure.recognitionFailed)
        } else {
            response = answer
        }
        let continuation = waiting
        let timer = self.timer
        let stop = self.stop
        waiting = nil
        self.timer = nil
        self.stop = nil
        lock.unlock()
        timer?.cancel()
        // Detach the continuation first. Cancelling the recognizer may
        // synchronously deliver an error or late final result.
        if stopping { stop?() }
        continuation?.resume(with: response)
    }
}
