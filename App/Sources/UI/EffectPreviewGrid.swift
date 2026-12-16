import EditorCore
import Foundation

/// The browser gets its own width inside the inspector's horizontal insets.
/// Resolve breakpoints from the host before the first thumbnail mounts.
struct EffectPreviewGrid: Equatable, Sendable {
    static let gap: CGFloat = 5
    static let minimum: CGFloat = 56
    static let kinds: [EffectKind] = [.motionBlur, .crop] + EffectKind.allCases.filter {
        $0 != .motionBlur && $0 != .crop && !EffectKind.gaming.contains($0)
    }

    let columns: Int
    private let shortGaussian: Bool
    private let shortDirectional: Bool

    init(width: CGFloat, scaledMinimum: CGFloat, accessibility: Bool) {
        let gap = Self.gap
        let minimum = max(Self.minimum, scaledMinimum)
        if !accessibility && width >= 3 * minimum + 2 * gap { columns = 3 }
        else if width >= 2 * minimum + gap { columns = 2 }
        else { columns = 1 }

        let cell = (width + gap) / CGFloat(columns) - gap
        let normalWidth = cell * Self.minimum / minimum
        shortGaussian = !accessibility && normalWidth < 66
        shortDirectional = !accessibility && normalWidth < 78
    }

    static func title(_ kind: EffectKind) -> String {
        kind == .gaussianBlur ? "Gaussian blur" : kind.title
    }

    func caption(_ kind: EffectKind) -> String {
        if shortGaussian && kind == .gaussianBlur { return "Gaussian" }
        if shortDirectional && kind == .directionalBlur { return "Dir. blur" }
        if shortDirectional && kind == .removeBackground { return "Remove BG" }
        if shortGaussian && kind == .kaleidoscope { return "Kaleido." }
        if shortGaussian && kind == .lensDistortion { return "Lens dist." }
        return Self.title(kind)
    }
}

/// The first page retains the familiar shortcut order. Every effect, including
/// the Gaming menu's effects, can also be browsed as a full thumbnail.
enum EffectPreviewCategory: String, CaseIterable {
    case video = "Video effects"
    case blur = "Blur"
    case colour = "Colour"
    case stylize = "Stylize"
    case transform = "Transform"
    case keying = "Keying"
    case all = "All effects"

    var kinds: [EffectKind] {
        switch self {
        case .video: return EffectPreviewGrid.kinds
        case .blur: return [.motionBlur, .gaussianBlur, .directionalBlur, .radialBlur]
        case .colour: return [.glow, .flash, .vignette, .posterize, .invert]
        case .stylize: return [.glitch, .vhs, .rgbSplit, .filmGrain, .pixelate, .outlineGlow, .radiantGlow, .sharpen]
        case .transform: return [.crop, .mirror, .kaleidoscope, .lensDistortion, .cameraShake, .zoomPunch, .letterbox]
        case .keying: return [.chromaKey, .removeBackground]
        case .all: return Self.alphabetical
        }
    }

    private static let alphabetical = EffectKind.allCases.sorted {
        EffectPreviewGrid.title($0).localizedStandardCompare(EffectPreviewGrid.title($1)) == .orderedAscending
    }
}

/// Search the whole library, including the effects outside the shortcut page.
/// Index titles once. Typing never opens a preview image or analyses a clip.
extension EffectPreviewCategory {
    private static let index: [(kind: EffectKind, text: String)] = alphabetical.map { kind in
        let section = allCases.first { $0 != .all && $0 != .video && $0.kinds.contains(kind) }
        var words = [EffectPreviewGrid.title(kind), section?.rawValue ?? ""]
        if section == .colour { words.append("color") }
        if section == .stylize { words.append("stylise") }
        if EffectKind.gaming.contains(kind) { words.append("gaming") }
        if kind == .chromaKey { words.append("green screen") }
        if kind == .radiantGlow { words.append("wide bloom linear light highlights") }
        return (kind, words.joined(separator: " ").lowercased())
    }

    func matching(_ search: String?) -> [EffectKind] {
        guard let search else { return kinds }
        let terms = search.lowercased().split(whereSeparator: { $0.isWhitespace })
        guard !terms.isEmpty else { return Self.alphabetical }
        return Self.index.compactMap { entry in
            terms.allSatisfy { entry.text.contains($0) } ? entry.kind : nil
        }
    }
}

struct EffectBrowserState {
    var category = EffectPreviewCategory.video
    var search: String?
    var previewFirst = false
}

/// Preview and drag apply only to the exact clip the user started with.
/// A selection, sequence or lock change must never redirect an edit.
struct EffectTarget: Equatable {
    let projectID: UUID
    let path: [UUID]
    let clip: Clip
    var group: EffectSelection? = nil
    var chosen: Set<UUID>? = nil
    var selectionID: UUID { group?.primary ?? clip.id }

    func accepts(_ project: Project, path current: [UUID], selection: UUID?) -> Bool {
        guard selection == selectionID, projectID == project.id, path == current,
              let index = project.locate(clip.id) else { return false }
        let track = project.tracks[index.track]
        guard !track.hidden, !track.locked, track.kind == .video, track.clips[index.clip] == clip else { return false }
        if let group {
            return !group.blocked && group == EffectSelection(project: project, path: current,
                                                              primary: selection, chosen: group.chosen)
        }
        return true
    }

    func dragType(session: UUID) -> String {
        EffectDragSnapshot.type(session: session, selection: selectionID)
    }
}
