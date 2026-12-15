import EditorCore
import SwiftUI
import UIKit

struct ShortcutEditor: View {
    let model: EditorModel
    @ObservedObject private var settings: ShortcutSettings
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var recording: EditorAction?
    @State private var restoring = false

    init(model: EditorModel) {
        self.model = model
        _settings = ObservedObject(wrappedValue: model.shortcuts)
    }

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let groups = model.actionsByCategory.compactMap { group -> (ActionCategory, [EditorAction])? in
            let matches = group.actions.filter { action in
                let keys = settings.shortcut(for: action.id)?.display ?? ""
                return term.isEmpty || action.title.localizedCaseInsensitiveContains(term)
                    || action.category.title.localizedCaseInsensitiveContains(term)
                    || keys.localizedCaseInsensitiveContains(term)
            }
            return matches.isEmpty ? nil : (group.category, matches)
        }
        let conflicts = settings.conflicts
        NavigationStack {
            List {
                ForEach(groups.indices, id: \.self) { i in
                    Section(groups[i].0.title) {
                        ForEach(groups[i].1) { action in
                            let key = settings.shortcut(for: action.id)
                            row(action, key: key, conflict: key.flatMap { conflicts[$0] } != nil)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .overlay {
                if groups.isEmpty { ContentUnavailableView.search(text: term) }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search shortcuts")
            .navigationTitle("Keyboard shortcuts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .bottomBar) {
                    Button("Restore defaults") { restoring = true }
                        .frame(minHeight: 44)
                        .disabled(settings.map.isDefault)
                }
            }
            .alert("Restore all shortcuts?", isPresented: $restoring) {
                Button("Restore defaults", role: .destructive) { model.resetShortcuts() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes all custom key assignments on this device.")
            }
            .sheet(item: $recording) { action in
                ShortcutRecorder(model: model, settings: settings, action: action)
                    .presentationDetents([.medium, .large])
            }
        }
    }

    private func row(_ action: EditorAction, key: KeyShortcut?, conflict: Bool) -> some View {
        Button {
            recording = action
        } label: {
            HStack(spacing: 10) {
                Image(systemName: action.symbol).frame(width: 20).foregroundStyle(Color.accentColor)
                Text(action.title).font(.subheadline)
                Spacer(minLength: 0)
                if conflict { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                Text(key?.display ?? "Set")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(key == nil ? Color.secondary : Color.primary)
                    .padding(.horizontal, 8)
                    .frame(minWidth: 48, minHeight: 28)
                    .background(Color(red: 0.15, green: 0.17, blue: 0.21), in: .rect(cornerRadius: 5))
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        .accessibilityLabel(action.title)
        .accessibilityValue((key?.display ?? "Unassigned") + (conflict ? ", shortcut conflict" : ""))
        .accessibilityHint("Record, clear or reset this shortcut.")
        .accessibilityIdentifier("shortcut." + action.id)
    }
}

private struct ShortcutRecorder: View {
    let model: EditorModel
    @ObservedObject var settings: ShortcutSettings
    let action: EditorAction
    @Environment(\.dismiss) private var dismiss
    @State private var candidate: KeyShortcut?
    @State private var failure: String?
    @State private var replacement: Replacement?

    private struct Replacement: Identifiable {
        let id: KeyShortcut
        let owners: [String]
    }

    var body: some View {
        let current = settings.shortcut(for: action.id)
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    LabeledContent("Current shortcut", value: current?.display ?? "Unassigned")
                    Text(candidate?.display ?? "Press a key combination")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 56)
                        .background(Color.accentColor.opacity(0.13), in: .rect(cornerRadius: 6))
                        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor) }
                    if let failure {
                        Text(failure).foregroundStyle(.orange)
                    } else {
                        Text("Use a connected keyboard. System shortcuts such as ⌘Tab and ⌘Space are reserved.")
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        if let candidate { assign(candidate) }
                    } label: {
                        Text("Assign shortcut").frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(candidate == nil)
                    Button("Clear shortcut") { assign(nil) }
                        .frame(minHeight: 44)
                        .disabled(current == nil)
                    Button("Reset shortcut") {
                        if let key = action.defaultShortcut,
                           !settings.map.actions(using: key, except: action.id).isEmpty {
                            assign(key)
                        } else {
                            model.resetShortcut(for: action.id)
                            dismiss()
                        }
                    }
                    .frame(minHeight: 44)
                    .disabled(current == action.defaultShortcut)
                    .accessibilityValue(action.defaultShortcut?.display ?? "Unassigned")
                }
                .font(.footnote)
                .padding()
            }
            .navigationTitle(action.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
            }
            .background {
                if replacement == nil {
                    ShortcutInput { shortcut in
                        if KeyShortcut.reserved.contains(shortcut) {
                            failure = "\(shortcut.display) is reserved by the system. Try another shortcut."
                            candidate = nil
                        } else {
                            failure = nil
                            candidate = shortcut
                        }
                    }
                }
            }
            .alert(item: $replacement) { request in
                let owners = request.owners.map { model.action($0)?.title ?? $0 }.joined(separator: ", ")
                return Alert(title: Text("Replace shortcut?"),
                             message: Text("\(request.id.display) will move from \(owners) to \(action.title)."),
                             primaryButton: .destructive(Text("Replace")) {
                                 assign(request.id, confirmed: request.owners)
                             }, secondaryButton: .cancel())
            }
        }
    }

    private func assign(_ shortcut: KeyShortcut?, confirmed: [String]? = nil) {
        do {
            // The mapping is shared across windows. Only replace assignments the user saw.
            let others = shortcut.map { settings.map.actions(using: $0, except: action.id) }
            try model.setShortcut(shortcut, for: action.id, replacing: confirmed != nil && confirmed == others)
            dismiss()
        } catch ShortcutError.conflict(let owners) {
            if let shortcut { replacement = Replacement(id: shortcut, owners: owners) }
        } catch ShortcutError.reserved {
            failure = "The system reserves this shortcut. Try another combination."
        } catch {
            failure = "That shortcut could not be assigned. Try another key."
        }
    }
}

/// Installed only while the recorder is visible. Key presses never run editing commands here.
private struct ShortcutInput: UIViewRepresentable {
    let record: (KeyShortcut) -> Void

    func makeUIView(context: Context) -> InputView {
        let view = InputView()
        view.record = record
        return view
    }

    func updateUIView(_ view: InputView, context: Context) {
        view.record = record
    }

    static func dismantleUIView(_ view: InputView, coordinator: ()) {
        view.record = nil
        view.resignFirstResponder()
    }

    final class InputView: UIView {
        var record: ((KeyShortcut) -> Void)?
        override var canBecomeFirstResponder: Bool { true }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, self.record != nil else { return }
                self.becomeFirstResponder()
            }
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            for press in presses {
                if let key = press.key, let shortcut = KeyShortcut(press: key) {
                    record?(shortcut)
                    return
                }
            }
            let other = presses.filter { $0.key == nil }
            if !other.isEmpty { super.pressesBegan(other, with: event) }
        }
    }
}
