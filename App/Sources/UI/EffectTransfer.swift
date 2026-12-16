import EditorCore
import SwiftUI

/// Only mounted pairs in the same editor share this identity. Detached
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
    func ready(_ model: EditorModel) -> Bool {
        model.isOpen && !model.retired && !model.isDragging && !model.isRecordingVoiceOver &&
            accepts(model.project, path: model.timelinePath, selection: model.selection)
    }

    @discardableResult
    func apply(_ kind: EffectKind, to model: EditorModel) -> Bool {
        guard kind != .unsupported, ready(model) else { return false }
        model.player.pause()
        return model.edit("Add effect") { _ = try $0.addEffect(kind, to: clip.id) }
    }

    func provider(_ kind: EffectKind, model: EditorModel, session: UUID) -> NSItemProvider {
        let provider = NSItemProvider()
        guard ready(model) else { return provider }
        provider.registerDataRepresentation(forTypeIdentifier: dragType(session: session),
                                            visibility: .ownProcess) { [weak model] complete in
            Task { @MainActor in
                guard let model, ready(model) else {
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
    @Environment(\.effectDragSession) private var session
    @State private var hovering = false

    func body(content: Content) -> some View {
        if controls, let session, let clip = model.selectedClip {
            let target = EffectTarget(projectID: model.project.id, path: model.timelinePath, clip: clip)
            let type = target.dragType(session: session)
            content
                .onDrop(of: [type], isTargeted: $hovering) { providers in
                    guard providers.count == 1, let provider = providers.first,
                          provider.registeredTypeIdentifiers == [type], target.ready(model) else { return false }
                    provider.loadDataRepresentation(forTypeIdentifier: type) { [weak model] data, _ in
                        guard let data, let kind = EffectKind(rawValue: String(decoding: data, as: UTF8.self)) else { return }
                        Task { @MainActor in
                            if let model { target.apply(kind, to: model) }
                        }
                    }
                    return true
                }
                .overlay {
                    if hovering {
                        Rectangle().strokeBorder(Studio.sky, lineWidth: 2)
                            .overlay {
                                Text("Add effect").font(.footnote.weight(.semibold))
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
