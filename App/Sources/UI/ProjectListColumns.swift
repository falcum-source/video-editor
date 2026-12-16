import EditorCore
import Foundation

/// Reserve the same Source slot on every row, including stills and titles.
struct ProjectListColumns {
    let fields: [MediaSortKey]
    let actions: CGFloat

    init(size: CGSize, source: Bool, largeText: Bool) {
        actions = source ? 88 : 44
        let available = size.width - actions - 12
        // Don't sacrifice the only visible source row in a short stack.
        guard !largeText, size.height >= 136, available >= 316 else { fields = []; return }
        var keys: [MediaSortKey] = [.duration, .usage]
        if available >= 416 { keys.append(.resolution) }
        if available >= 484 { keys.append(.frameRate) }
        fields = keys
    }

    static func width(_ key: MediaSortKey) -> CGFloat {
        switch key {
        case .duration, .resolution: 100
        case .frameRate: 68
        default: 56
        }
    }

    static func label(_ key: MediaSortKey) -> String {
        switch key {
        case .usage: "Uses"
        case .frameRate: "FPS"
        default: key.title
        }
    }

    static func value(_ key: MediaSortKey, item: PanelItem, duration: String) -> String {
        switch key {
        case .duration: return item.duration > .zero ? duration : "—"
        case .usage: return String(item.usageCount)
        case .resolution: return item.width > 0 && item.height > 0 ? "\(item.width)×\(item.height)" : "—"
        case .frameRate:
            guard let rate = item.frameRate else { return "—" }
            return rate.framesPerSecond.formatted(.number.precision(.fractionLength(0...3)))
        default: return item.name
        }
    }
}
