import Combine
import SwiftUI

// A window addresses a live editor, not a saved project. A restored scene must never
// open a second copy, even if a different editor has since opened that same project.
@MainActor
final class EffectWindowStore: ObservableObject {
    struct Session {
        weak var model: EditorModel?
        let mask: Binding<UUID?>
    }

    @Published private(set) var sessions: [UUID: Session] = [:]

    func connect(_ id: UUID, model: EditorModel, mask: Binding<UUID?>) {
        sessions[id] = Session(model: model, mask: mask)
    }

    func disconnect(_ id: UUID) {
        if sessions[id] != nil { sessions.removeValue(forKey: id) }
    }
}

struct EffectControlsWindow: View {
    let id: UUID?
    @ObservedObject var store: EffectWindowStore
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        Group {
            if let id, let session = store.sessions[id], let model = session.model {
                WindowInspector(model: model) { dismissWindow(value: id) }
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
        .background(Color(red: 0.106, green: 0.118, blue: 0.149).ignoresSafeArea())
    }
}

private struct WindowInspector: View {
    @ObservedObject var model: EditorModel
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Effect Controls")
                    .font(.footnote.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("controls.window.title")
                Spacer(minLength: 0)
                Text(model.project.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Button(action: close) {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Close controls window")
            }
            .padding(.leading, 12)
            .overlay(alignment: .bottom) { Rectangle().fill(Color.accentColor).frame(height: 2) }
            EditorEffects(model: model, controls: true, paired: false, revealControls: {})
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .disabled(!model.isOpen || model.isRecordingVoiceOver || model.isImporting)
        }
    }
}
