import EditorCore
import Foundation

/// Favorites are device preferences. Keep separate namespaces for the two
/// catalogs so a future template cannot steal a creator preset's star.
enum TemplateEntry: Hashable {
    case graphic(GraphicTemplate)
    case creator(CreatorPreset)

    var key: String {
        switch self {
        case .graphic(let item): "graphic." + item.rawValue
        case .creator(let item): "creator." + item.rawValue
        }
    }

    var title: String {
        switch self {
        case .graphic(let item): item.title
        case .creator(let item): item.title
        }
    }
}

struct TemplateFavorites {
    static let key = "studio.templateFavorites"
    private var ids: Set<String>

    init(_ raw: String) {
        ids = Set(raw.split(separator: ",").map(String.init))
    }

    func contains(_ entry: TemplateEntry) -> Bool { ids.contains(entry.key) }

    /// Retain unknown IDs if a newer catalog has also written this preference.
    func toggling(_ entry: TemplateEntry) -> String {
        var next = ids
        if !next.insert(entry.key).inserted { next.remove(entry.key) }
        return next.sorted().joined(separator: ",")
    }
}

enum TemplateBackdrop: String, CaseIterable {
    case dusk, daylight, transparency, black

    var title: String {
        switch self {
        case .dusk: "Blue hour"
        case .daylight: "Daylight"
        case .transparency: "Transparency"
        case .black: "Black"
        }
    }

    /// Matches the short-side margins used to lay out the graphics.
    static func safeArea(in size: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0 else { return .zero }
        let unit = min(size.width, size.height)
        let tall = TemplateAspect(ratio: Double(size.width / size.height)) == .portrait
        let horizontal = unit * 0.07
        let top = unit * (tall ? 0.2 : 0.07)
        let bottom = unit * (tall ? 0.42 : 0.08)
        return CGRect(x: horizontal, y: top, width: size.width - 2 * horizontal, height: size.height - top - bottom)
    }
}
