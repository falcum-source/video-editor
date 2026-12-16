import EditorCore
import Foundation

/// The video part of the timeline's visible selection (including grouped
/// pictures). A linked audio lane is not a second video effect target.
struct EffectSelection: Equatable {
    let projectID: UUID
    let path: [UUID]
    let primary: UUID?
    let chosen: Set<UUID>
    let clips: [Clip]
    let blocked: Bool

    init?(project: Project, path: [UUID], primary: UUID?, chosen: Set<UUID>) {
        var ids = chosen
        if let primary { ids.insert(primary) }
        if ids.count == 1, let id = ids.first, let only = project.clip(id), only.groupID == nil && only.linkID == nil {
            return nil
        }
        guard !ids.isEmpty else { return nil }
        let selected = Set(project.selectionClosure(Array(ids)))
        var pictures = [Clip]()
        var unavailable = false
        for track in project.tracks where track.kind == .video {
            for clip in track.clips where selected.contains(clip.id) {
                pictures.append(clip)
                if track.locked || track.hidden { unavailable = true }
            }
        }
        guard pictures.count > 1 else { return nil }
        if let index = pictures.firstIndex(where: { $0.id == primary }), index != 0 {
            pictures.insert(pictures.remove(at: index), at: 0)
        }
        projectID = project.id
        self.path = path
        self.primary = primary
        self.chosen = chosen
        clips = pictures
        blocked = unavailable
    }

    /// Match by kind and occurrence, independent of other intervening effects.
    /// Never use raw array offsets across clips or infer a match for unknown kinds.
    var shared: [SharedEffect] {
        let stacks = clips.map { Dictionary(grouping: $0.effects, by: \.kind) }
        var ranks = [EffectKind: Int]()
        var rows = [SharedEffect]()
        for (index, effect) in clips[0].effects.enumerated() where effect.kind != .unsupported {
            let rank = ranks[effect.kind, default: 0]
            ranks[effect.kind] = rank + 1
            let matches = stacks.compactMap { stack -> Effect? in
                guard let group = stack[effect.kind], group.indices.contains(rank) else { return nil }
                return group[rank]
            }
            if matches.count == clips.count {
                rows.append(SharedEffect(selection: self, effects: matches, index: index))
            }
        }
        return rows
    }

    /// A drop on an unselected clip always affects only that clip.
    static func destinations(in project: Project, target: UUID, selection: EffectSelection?) throws -> [UUID] {
        guard let index = project.locate(target) else { throw EditError.noSuchClip }
        let track = project.tracks[index.track]
        guard track.kind == .video else { throw EditError.wrongTrackKind }
        guard !track.hidden && !track.locked else { throw EditError.trackLocked }
        guard let selection, selection.clips.contains(where: { $0.id == target }) else { return [target] }
        guard !selection.blocked, selection == EffectSelection(project: project, path: selection.path,
            primary: selection.primary, chosen: selection.chosen) else { throw EditError.trackLocked }
        return selection.clips.map(\.id)
    }
}

struct SharedEffect: Identifiable {
    let selection: EffectSelection
    let effects: [Effect]
    let index: Int
    var id: UUID { effects[0].id }
    var mixedEnabled: Bool { effects.contains { $0.enabled != effects[0].enabled } }

    func animatedClip(_ key: String) -> Clip? {
        for (clip, effect) in zip(selection.clips, effects) where effect.parameters[key]?.isAnimated == true {
            return clip
        }
        return nil
    }

    func editable(_ key: String, at time: Time) -> Bool {
        !selection.blocked && zip(selection.clips, effects).allSatisfy { clip, effect in
            effect.parameters[key]?.isAnimated != true || (clip.start...clip.end).contains(time)
        }
    }

    func mixed(_ key: String, at time: Time) -> Bool {
        let first = effects[0].value(key, at: selection.clips[0].sourceTime(at: time))
        return zip(selection.clips, effects).dropFirst().contains { clip, effect in
            abs(effect.value(key, at: clip.sourceTime(at: time)) - first) > 1e-6
        }
    }

    enum Change {
        case enable(Bool), remove, value(String, Double, Time)
    }

    /// Call inside one History.perform. Validate before touching any member.
    func apply(_ change: Change, to project: inout Project, dragging: Bool = false) throws {
        guard let current = EffectSelection(project: project, path: selection.path, primary: selection.primary,
                                            chosen: selection.chosen), !current.blocked, !selection.blocked,
              current.projectID == selection.projectID else { throw EditError.trackLocked }
        if current != selection {
            // UIKit may send a second sample before SwiftUI hands the slider
            // the updated value. Only accept a drag over the same effect IDs.
            guard dragging, case .value = change,
                  current.clips.map(\.id) == selection.clips.map(\.id),
                  current.shared.first(where: { $0.id == id })?.effects.map(\.id) == effects.map(\.id)
            else { throw EditError.noSuchClip }
        }
        if case .value(let key, _, let time) = change,
           !editable(key, at: project.settings.frameRate.snap(time)) { throw EditError.outOfRange }
        for (clip, effect) in zip(selection.clips, effects) {
            switch change {
            case .enable(let on): try project.setEffectEnabled(effect.id, in: clip.id, on)
            case .remove: try project.removeEffect(effect.id, from: clip.id)
            case .value(let key, let value, let time):
                try project.setEffectParameter(key, of: effect.id, in: clip.id, to: value,
                                               at: effect.parameters[key]?.isAnimated == true ? time : nil)
            }
        }
    }
}
