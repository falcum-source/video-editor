import EditorCore
import SwiftUI

/// Only destinations in the same editor share this identity. Detached
/// windows, clipboard import and other projects aren't destinations.
private struct EffectDragSession: EnvironmentKey {
    static let defaultValue: UUID? = nil
}

extension EnvironmentValues {
    var effectDragSession: UUID? {
        get { self[EffectDragSession.self] }
        set { self[EffectDragSession.self] = newValue }
    }
}

@MainActor
extension EffectTarget {
    init(model: EditorModel, clip: Clip, group: EffectSelection?) {
        self.init(projectID: model.project.id, path: model.timelinePath, clip: clip,
                  group: group, chosen: model.selectedClipIDs)
    }

    func ready(_ model: EditorModel) -> Bool {
        model.isOpen && !model.retired && !model.isDragging && !model.isRecordingVoiceOver &&
            (chosen == nil || chosen == model.selectedClipIDs) && (group != nil || model.selectedPictures == nil) &&
            accepts(model.project, path: model.timelinePath, selection: model.selection)
    }

    @discardableResult
    func apply(_ kind: EffectKind, to model: EditorModel) -> Bool {
        guard kind != .unsupported, ready(model) else { return false }
        return model.addBrowserEffect(kind, to: clip.id, group: group)
    }

    func apply(_ preset: EffectPreset, to model: EditorModel) -> Bool {
        guard ready(model) else { return false }
        model.player.pause()
        let time = model.player.time
        let done = model.edit(preset.name) { project in
            let ids = try EffectSelection.destinations(in: project, target: clip.id, selection: group)
            for id in ids { try project.applyEffectPreset(preset, to: id, at: time) }
        }
        if !done { model.message = "Couldn’t apply this preset. Check the selected video tracks." }
        return done
    }
}

@MainActor
extension EditorModel {
    var selectedPictures: EffectSelection? {
        EffectSelection(project: project, path: timelinePath, primary: selection, chosen: selectedClipIDs)
    }

    @discardableResult
    func addBrowserEffect(_ kind: EffectKind, to target: UUID, group: EffectSelection?) -> Bool {
        guard kind != .unsupported, !isDragging, isOpen, !retired, !isRecordingVoiceOver else { return false }
        player.pause()
        let done = edit("Add effect") { project in
            let ids = try EffectSelection.destinations(in: project, target: target, selection: group)
            for id in ids { try project.addEffect(kind, to: id) }
        }
        if !done { message = "No effects added. Show and unlock all selected video tracks or change the selection." }
        return done
    }

    @discardableResult
    func editShared(_ row: SharedEffect, _ change: SharedEffect.Change, action: String) -> Bool {
        let target = row.selection
        guard isOpen, !retired, !isRecordingVoiceOver, target.path == timelinePath,
              target.primary == selection, target.chosen == selectedClipIDs else { return false }
        let dragging = isDragging
        if !dragging { player.pause() }
        let done = edit(action) { try row.apply(change, to: &$0, dragging: dragging) }
        if !done, !dragging { message = "No effects changed. Check the selection and playhead, then try again." }
        return done
    }
}

@MainActor
extension EffectDragSnapshot {
    init(_ model: EditorModel) {
        self.init(project: model.rootProject, path: model.timelinePath, selection: model.selection, chosen: model.selectedClipIDs)
    }

    func ready(_ model: EditorModel) -> Bool {
        ProjectItemTransfer.ready(model) &&
            matches(model.rootProject, path: model.timelinePath, selection: model.selection, chosen: model.selectedClipIDs)
    }

    static func provider(_ kind: EffectKind, source: EffectTarget?, model: EditorModel, session: UUID) -> NSItemProvider {
        let provider = NSItemProvider()
        guard ProjectItemTransfer.ready(model), source?.selectionID == model.selection,
              source?.ready(model) != false else { return provider }
        let snapshot = Self(model)
        let type = Self.type(session: session, selection: snapshot.selection)
        provider.registerDataRepresentation(forTypeIdentifier: type,
                                            visibility: .ownProcess) { [weak model] complete in
            Task { @MainActor in
                guard let model, snapshot.ready(model) else {
                    complete(nil, CocoaError(.userCancelled))
                    return
                }
                complete(Data(kind.rawValue.utf8), nil)
            }
            return nil
        }
        return provider
    }
}

struct EffectDropTarget: ViewModifier {
    let model: EditorModel
    let controls: Bool
    let group: EffectSelection?
    @Environment(\.effectDragSession) private var session
    @State private var hovering = false

    func body(content: Content) -> some View {
        if controls, let session, let clip = model.selectedClip {
            let target = EffectTarget(model: model, clip: group?.clips.first ?? clip, group: group)
            let type = target.dragType(session: session)
            content
                .onDrop(of: [type], isTargeted: $hovering) { providers in
                    guard providers.count == 1, let provider = providers.first,
                          provider.registeredTypeIdentifiers == [type], target.ready(model) else { return false }
                    let snapshot = EffectDragSnapshot(model)
                    provider.loadDataRepresentation(forTypeIdentifier: type) { [weak model] data, _ in
                        guard let data, let kind = EffectKind(rawValue: String(decoding: data, as: UTF8.self)) else { return }
                        Task { @MainActor in
                            if let model, snapshot.ready(model) { target.apply(kind, to: model) }
                        }
                    }
                    return true
                }
                .overlay {
                    if hovering {
                        Rectangle().strokeBorder(Studio.sky, lineWidth: 2)
                            .overlay {
                                Text(group.map { "Add to \($0.clips.count) clips" } ?? "Add effect").font(.footnote.weight(.semibold))
                                    .padding(6).background(WorkspaceStrip.surface)
                            }
                            .allowsHitTesting(false)
                    }
                }
        } else {
            content
        }
    }
}
