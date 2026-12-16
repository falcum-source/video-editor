import Foundation

/// A late availability result must never enable a different pair, even if
/// the user changes languages while iOS is checking the downloads.
struct CaptionTranslationChoice {
    struct Pair: Equatable {
        let from: Locale.Language
        let to: Locale.Language
    }

    var source: Locale.Language? { didSet { if source != oldValue { result = nil } } }
    var target: Locale.Language? { didSet { if target != oldValue { result = nil } } }
    private var checked: Pair?
    private var result: CaptionTranslationStatus?

    var pair: Pair? {
        guard let source, let target else { return nil }
        return Pair(from: source, to: target)
    }

    var sameLanguage: Bool {
        guard let pair else { return false }
        return pair.from.minimalIdentifier == pair.to.minimalIdentifier
    }

    mutating func received(_ status: CaptionTranslationStatus, for requested: Pair) {
        guard requested == pair else { return }
        checked = requested
        result = status
    }

    var status: CaptionTranslationStatus? {
        guard !sameLanguage else { return .unsupported }
        return checked == pair ? result : nil
    }

    var action: String? {
        switch status {
        case .ready: "Translate"
        case .needsDownload: "Download & translate"
        default: nil
        }
    }

    var explanation: String {
        if sameLanguage { return "Choose two different languages." }
        switch status {
        case .ready: return "Ready offline. Translation stays on this device."
        case .needsDownload: return "Apple will ask to download languages. Translation stays on this device."
        case .unsupported: return "Apple can’t translate between these languages."
        case .unavailable: return "Translating captions needs iOS 18 or later."
        case nil: return pair == nil ? "Choose both languages. Translation stays on this device." : "Checking availability…"
        }
    }
}
