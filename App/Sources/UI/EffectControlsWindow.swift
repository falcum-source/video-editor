import Combine
import SwiftUI
import UIKit

/// Capture the actual editor window. A menu action can run while a different
/// Stage Manager window is key, even another editor of the same project.
struct EffectWindowAnchor: UIViewRepresentable {
    private final class Reference {
        weak var view: UIView?
    }

    private let reference = Reference()
    var scene: UIWindowScene? { reference.view?.window?.windowScene }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        reference.view = view
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        reference.view = uiView
    }
}

// A window addresses a live editor, not a saved project. A restored scene must never
// open a second copy, even if a different editor has since opened that same project.
@MainActor
final class EffectWindowStore: ObservableObject {
    final class Session {
        weak var model: EditorModel?
        let mask: Binding<UUID?>
        weak var origin: UIWindowScene?
        var activation: AnyCancellable?
        var closeRequest: UUID?

        init(model: EditorModel, mask: Binding<UUID?>, origin: UIWindowScene?) {
            self.model = model
            self.mask = mask
            self.origin = origin
        }
    }

    @Published private(set) var sessions: [UUID: Session] = [:]

    func connect(_ id: UUID, model: EditorModel, mask: Binding<UUID?>, origin: UIWindowScene?) {
        sessions[id] = Session(model: model, mask: mask, origin: origin)
    }

    func disconnect(_ id: UUID) {
        if sessions[id] != nil { sessions.removeValue(forKey: id) }
    }

    // Dismissing the only foreground window sends a full-screen iPad to
    // SpringBoard. On explicit Close, wait for this editor to become active.
    // Never create a scene or redirect an orphan to a replacement project.
    func close(_ id: UUID, dismiss: @escaping () -> Void) {
        guard let session = sessions[id], let model = session.model, !model.retired,
              let editor = session.origin, editor.activationState != .unattached,
              editor.activationState != .foregroundActive else {
            dismiss()
            return
        }
        guard session.closeRequest == nil else { return }
        let request = UUID()
        session.closeRequest = request
        let finish = { [weak self, weak session] in
            guard let session, self?.sessions[id] === session, session.closeRequest == request else { return }
            session.closeRequest = nil
            session.activation = nil
            dismiss()
        }
        session.activation = NotificationCenter.default.publisher(for: UIScene.didActivateNotification, object: editor)
            .sink { _ in finish() }
        UIApplication.shared.requestSceneSessionActivation(editor.session, userActivity: nil, options: nil) { _ in
            // iPadOS can deny a scene change. Close must still work.
            finish()
        }
        // A scene can disconnect between the request and its activation.
        // Don't leave the inspector waiting for an event that never arrives.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { finish() }
    }
}

struct EffectControlsWindow: View {
    let id: UUID?
    @ObservedObject var store: EffectWindowStore
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        Group {
            if let id, let session = store.sessions[id], let model = session.model {
                WindowInspector(model: model) {
                    store.close(id) { [dismissWindow] in dismissWindow(value: id) }
                }
                .environment(\.editingMask, session.mask)
            } else {
                ContentUnavailableView {
                    Label("Editor closed", systemImage: "slider.horizontal.3")
                } description: {
                    Text("Open a project and choose Open Effect Controls Window in Layout.")
                } actions: {
                    if let id {
                        Button("Close window") { dismissWindow(value: id) }
                            .frame(minHeight: 44)
                    }
                }
            }
        }
        .background(WorkspaceStrip.surface.ignoresSafeArea())
    }
}

private struct WindowInspector: View {
    @ObservedObject var model: EditorModel
    let close: () -> Void
    @Environment(\.scenePhase) private var phase

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                WorkspaceTab(title: "Effect Controls", selected: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("controls.window.title")
                Spacer(minLength: 0)
                Text(model.project.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Button(action: close) {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Close controls window")
            }
            .background { WorkspaceStrip() }
            EditorEffects(model: model, controls: true, paired: false, revealControls: {})
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .disabled(!model.isOpen || model.isRecordingVoiceOver || model.isImporting)
        }
        .modifier(EditorKeyboard(model: model, enabled: phase == .active && model.keyboardReady,
                                 scope: .inspector, run: { model.perform(actionID: $0) }))
    }
}
