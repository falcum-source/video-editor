import EditorCore
import Foundation
#if canImport(Translation)
import Translation
#endif

// Captions translated into another language with Apple's Translation framework (iOS 18 and later, on the device),
// as a new captions track ("Captions (fr)") with the same timing, look and place (Core: addTranslatedCaptions).
// A translation has no heard timing: its words are spread over each caption by length.
//
// Apple only hands out a `TranslationSession` through SwiftUI: the screen puts
// `.translationTask(configuration) { session in await model.translateCaptions(trackID:to:using:) }` on a view, with
// `TranslationSession.Configuration(source:target:)` set when the user taps Translate (setting it again, or calling
// `invalidate()`, runs it again). The system asks to download the languages when needed. On iOS 17 the screen
// shows `CaptionTranslationStatus.unavailable`'s message instead.

/// Whether captions can be translated between two languages here.
enum CaptionTranslationStatus: Equatable {
    /// Both languages are on the device: translates at once, offline.
    case ready
    /// Supported; the system asks to download the languages first.
    case needsDownload
    /// Apple doesn't translate between these two.
    case unsupported
    /// This device's iOS has no Translation framework (before iOS 18).
    case unavailable

    var message: String? {
        switch self {
        case .ready: return nil
        case .needsDownload: return "The languages will be downloaded first."
        case .unsupported: return "Apple can't translate between these languages."
        case .unavailable: return "Translating captions needs iOS 18 or later."
        }
    }
}

/// Translate only enabled titles. Keep the source track alongside the requests
/// so an answer received after a censor, timing change or deletion is discarded.
struct CaptionTranslationRequest: Sendable {
    let track: Track
    let lines: [(id: UUID, text: String)]

    init?(project: Project, trackID: UUID?) {
        guard let id = trackID ?? project.captionTracks.first?.id, let source = project.track(id) else { return nil }
        track = source
        // One media item per caption. Repeated linear lookups block the
        // inspector on long interviews before translation even starts.
        let titles = Set(project.media.lazy.filter { $0.kind == .title }.map(\.id))
        lines = source.clips.compactMap { clip in
            guard clip.isEnabled, titles.contains(clip.mediaID),
                  let text = clip.title?.text.split(whereSeparator: \.isNewline).joined(separator: " "),
                  !text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return (clip.id, text)
        }
        guard !lines.isEmpty else { return nil }
    }

    var canHideSource: Bool {
        CaptionGenerationReview.canHide(track) && lines.count == track.clips.lazy.filter(\.isEnabled).count
    }

    func complete(_ answers: [UUID: String]) -> Bool {
        answers.count == lines.count && lines.allSatisfy {
            answers[$0.id]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
    }
}

extension EditorModel {
    /// The Translation framework is there (iOS 18 and later).
    static var canTranslateCaptions: Bool {
        #if canImport(Translation)
        if #available(iOS 18.0, *) { return true }
        #endif
        return false
    }

    /// The languages Apple can translate captions into or from, by name (empty before iOS 18).
    @MainActor
    func captionTranslationLanguages() async -> [(language: Locale.Language, name: String)] {
        #if canImport(Translation)
        if #available(iOS 18.0, *) {
            let languages = await LanguageAvailability().supportedLanguages
            return languages.map { language in
                let id = language.minimalIdentifier
                return (language, Locale.current.localizedString(forIdentifier: id) ?? id)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        #endif
        return []
    }

    /// Whether captions can be translated from `source` (nil: worked out from the text) to `target`.
    @MainActor
    func captionTranslationStatus(from source: Locale.Language?, to target: Locale.Language) async -> CaptionTranslationStatus {
        #if canImport(Translation)
        if #available(iOS 18.0, *) {
            guard let source else { return .needsDownload }
            let status = await LanguageAvailability().status(from: source, to: target)
            switch status {
            case .installed: return .ready
            case .supported: return .needsDownload
            case .unsupported: return .unsupported
            @unknown default: return .unsupported
            }
        }
        #endif
        return .unavailable
    }

    #if canImport(Translation)
    /// Translates every enabled caption of a track (nil: the top captions track) with a session the screen got from
    /// `.translationTask`, and puts the translation on a new captions track on top: one undo step ("Translate
    /// captions"). Each caption is sent whole (its lines joined), so the translation can reorder words within it;
    /// captions keep their times. `style` sets the line length for the new text (its look comes from each
    /// caption). Gives the new track's id; nil, with `message`, when nothing was translated (also when the user
    /// declined the download).
    @available(iOS 18.0, *)
    @MainActor
    @discardableResult
    func translateCaptions(trackID: UUID? = nil, to target: Locale.Language, using session: TranslationSession,
                           style: CaptionStyle = CaptionStyle(), hideSource: Bool = false,
                           stillCurrent: @MainActor () -> Bool = { true }) async -> UUID? {
        guard !Task.isCancelled, !isGone, stillCurrent() else { return nil }
        guard let request = CaptionTranslationRequest(project: project, trackID: trackID) else {
            message = "There are no captions to translate."
            return nil
        }
        let requests = request.lines.map {
            TranslationSession.Request(sourceText: $0.text, clientIdentifier: $0.id.uuidString)
        }
        var translations: [UUID: String] = [:]
        do {
            try await session.prepareTranslation()
            try Task.checkCancellation()
            guard !isGone, stillCurrent() else { return nil }
            guard project.track(request.track.id) == request.track else {
                message = "The captions changed. Translate the updated track again."
                return nil
            }
            let responses = try await session.translations(from: requests)
            for response in responses {
                guard let key = response.clientIdentifier, let clipID = UUID(uuidString: key) else { continue }
                translations[clipID] = response.targetText
            }
        } catch is CancellationError {
            return nil
        } catch {
            guard !Task.isCancelled, !isGone, stillCurrent() else { return nil }
            message = "Couldn't translate the captions: \(error.localizedDescription)"
            return nil
        }
        return await finishCaptionTranslation(request, answers: translations, language: target.minimalIdentifier,
                                              style: style, hideSource: hideSource, stillCurrent: stillCurrent)
    }
    #endif

    @MainActor
    func finishCaptionTranslation(_ request: CaptionTranslationRequest, answers: [UUID: String],
                                  language: String, style: CaptionStyle, hideSource: Bool = false,
                                  stillCurrent: @MainActor () -> Bool = { true }) async -> UUID? {
        // An edit during a drag would be folded into its undo step. A cancelled
        // sleep throws immediately, so exit instead of polling on the main actor.
        while isDragging {
            guard !isGone, stillCurrent() else { return nil }
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return nil }
        }
        guard !Task.isCancelled, !isGone, stillCurrent() else { return nil }
        guard project.track(request.track.id) == request.track, !hideSource || request.canHideSource else {
            message = "The captions changed. Translate the updated track again."
            return nil
        }
        guard request.complete(answers) else {
            message = "Some captions couldn’t be translated. No track was added."
            return nil
        }
        var made: UUID?
        let done = edit("Translate captions") { p in
            let id = try p.addTranslatedCaptions(from: request.track.id, translations: answers,
                                                  language: language, style: style)
            guard p.track(id)?.clips.count == request.lines.count else { throw CaptionError.nothingToCaption }
            CaptionTimelineBounds.ensureVisible(trackID: id, in: &p)
            if hideSource {
                guard let index = p.tracks.firstIndex(where: { $0.id == request.track.id }),
                      p.tracks[index] == request.track else { throw EditError.trackLocked }
                p.tracks[index].hidden = true
            }
            made = id
        }
        if !done { message = "Couldn't put the translated captions on the timeline." }
        return done ? made : nil
    }
}
