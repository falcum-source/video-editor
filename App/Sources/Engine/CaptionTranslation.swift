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
            let status = try? await LanguageAvailability().status(from: source, to: target)
            switch status {
            case .installed?: return .ready
            case .supported?: return .needsDownload
            case .unsupported?: return .unsupported
            default: return .unsupported
            }
        }
        #endif
        return .unavailable
    }

    #if canImport(Translation)
    /// Translates every caption of a track (nil: the top captions track) with a session the screen got from
    /// `.translationTask`, and puts the translation on a new captions track on top: one undo step ("Translate
    /// captions"). Each caption is sent whole (its lines joined), so the translation can reorder words within it;
    /// captions keep their times. `style` sets the line length for the new text (its look comes from each
    /// caption). Gives the new track's id; nil, with `message`, when nothing was translated (also when the user
    /// declined the download).
    @available(iOS 18.0, *)
    @MainActor
    @discardableResult
    func translateCaptions(trackID: UUID? = nil, to target: Locale.Language, using session: TranslationSession,
                           style: CaptionStyle = CaptionStyle()) async -> UUID? {
        guard let id = trackID ?? project.captionTracks.first?.id, let track = project.track(id) else {
            message = "There are no captions to translate."
            return nil
        }
        let requests = track.clips.compactMap { clip -> TranslationSession.Request? in
            guard let text = clip.title?.text.split(whereSeparator: \.isNewline).joined(separator: " "),
                  !text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return TranslationSession.Request(sourceText: text, clientIdentifier: clip.id.uuidString)
        }
        guard !requests.isEmpty else {
            message = "There are no captions to translate."
            return nil
        }
        var translations: [UUID: String] = [:]
        do {
            try await session.prepareTranslation()
            let responses = try await session.translations(from: requests)
            for response in responses {
                guard let key = response.clientIdentifier, let clipID = UUID(uuidString: key) else { continue }
                translations[clipID] = response.targetText
            }
        } catch is CancellationError {
            return nil
        } catch {
            message = "Couldn't translate the captions: \(error.localizedDescription)"
            return nil
        }
        // A drag takes every change into its own undo step: this waits for its end.
        while isDragging { try? await Task.sleep(nanoseconds: 100_000_000) }
        guard !isGone else { return nil }
        var made: UUID?
        let done = edit("Translate captions") { p in
            made = try p.addTranslatedCaptions(from: id, translations: translations,
                                               language: target.minimalIdentifier, style: style)
        }
        if !done { message = "Couldn't put the translated captions on the timeline." }
        return done ? made : nil
    }
    #endif
}
