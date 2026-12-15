import SwiftUI

struct ClipEditMenu: View {
    @ObservedObject var model: EditorModel
    @State private var options: Options?
    @State private var pending: String?
    @State private var confirming = false
    @State private var running = false
    @Environment(\.dynamicTypeSize) private var typeSize

    // Evaluate the selection and clipboard only when opening. The action checks again before editing.
    private struct Options: Identifiable {
        let id = UUID()
        let commands: [EditorAction]
        let enabled: Set<String>

        @MainActor
        init(model: EditorModel) {
            let ids = ["edit.cut", "edit.copy", "media.paste", "edit.pasteInsert",
                       "edit.duplicate", "edit.selectAll", "edit.group", "edit.ungroup"]
            commands = ids.compactMap { model.action($0) }
            enabled = Set(commands.filter { $0.isEnabled(model) }.map(\.id))
        }
    }

    private var available: Bool {
        model.isOpen && !model.isImporting && !model.isDragging && !model.isRecordingVoiceOver
            && !model.exporter.isExporting && !running
    }

    var body: some View {
        Button {
            model.player.pause()
            options = Options(model: model)
        } label: {
            Text("Edit")
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .disabled(!available)
        .accessibilityLabel("Edit clips")
        .accessibilityIdentifier("timeline.edit")
        .popover(item: $options) { menu in
            commands(menu)
                .frame(idealWidth: 370, idealHeight: typeSize.isAccessibilitySize ? 530 : 345)
                .presentationCompactAdaptation(.sheet)
                .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(345), .large])
                .onDisappear(perform: runPending)
                .preferredColorScheme(.dark)
        }
    }

    private func commands(_ menu: Options) -> some View {
        let count = typeSize.isAccessibilitySize ? 1 : 2
        let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: count)
        return VStack(spacing: 8) {
            HStack {
                Text("Edit clips").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { options = nil } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Close clip editing")
            }
            ScrollView {
                LazyVGrid(columns: columns, spacing: 6) {
                    ForEach(menu.commands) { action in
                        let enabled = menu.enabled.contains(action.id)
                        Button {
                            if action.id == "media.paste" && model.canPasteClips {
                                confirming = true
                            } else {
                                choose(action.id)
                            }
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: action.symbol)
                                    .foregroundStyle(Color(red: 0.49, green: 0.75, blue: 1))
                                    .frame(width: 20)
                                Text(action.title)
                            }
                            .font(.subheadline.weight(.medium))
                            .multilineTextAlignment(.leading)
                            .padding(.horizontal, 8)
                            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                            .background(Color.white.opacity(0.06), in: .rect(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(action.title)
                        .accessibilityHint(action.summary)
                        .accessibilityIdentifier("clips.\(action.id)")
                        .disabled(!enabled)
                        .opacity(enabled ? 1 : 0.45)
                    }
                }
                Text("Paste Insert moves later clips to make room.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .padding(.top, 6)
            }
        }
        .padding(14)
        .background(Color(red: 0.106, green: 0.118, blue: 0.149))
        .alert("Paste copied clips?", isPresented: $confirming) {
            Button("Paste Insert") { choose("edit.pasteInsert") }
            Button("Overwrite", role: .destructive) { choose("edit.paste") }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Overwrite replaces overlapping clips at the playhead. Paste Insert keeps them and moves them later.")
        }
    }

    private func choose(_ id: String) {
        pending = id
        options = nil
    }

    private func runPending() {
        guard let id = pending else { return }
        pending = nil
        guard available else { return }
        running = true
        // Let the menu close first so the editor can present an import or locked-track error.
        Task { @MainActor in
            defer { running = false }
            if id == "media.paste" && model.canPasteClips {
                model.message = "The clipboard changed. Choose Paste again to confirm how to place the clips."
                return
            }
            if !(await model.performAndWait(actionID: id)), model.message == nil {
                model.message = "This edit is no longer available. Check the selection and clipboard."
            }
        }
    }
}
