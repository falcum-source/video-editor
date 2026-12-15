import SwiftUI

struct ClipEditMenu: View {
    @ObservedObject var model: EditorModel
    @State private var options: Options?
    @State private var pending: String?
    @State private var confirming = false
    @State private var running = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var widthClass

    private struct TriggerStyle: ButtonStyle {
        let presented: Bool
        let compact: Bool
        @Environment(\.isEnabled) private var enabled

        func makeBody(configuration: Configuration) -> some View {
            let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
            let sky = Color(red: 0.49, green: 0.75, blue: 1)
            let pressed = configuration.isPressed
            let active = presented ? Color(red: 0.15, green: 0.294, blue: 0.44)
                                   : Color(red: 0.106, green: 0.173, blue: 0.25)
            let colors = (presented || pressed) ? [active, active] : [
                Color(red: 0.169, green: 0.239, blue: 0.329),
                Color(red: 0.125, green: 0.188, blue: 0.263)
            ]
            return configuration.label
                .foregroundStyle(sky)
                .frame(width: compact ? 40 : 80, height: 34)
                .background {
                    shape.fill(LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom))
                        .shadow(color: .black.opacity(pressed ? 0 : 0.32), radius: 1, y: 1)
                }
                .overlay { shape.strokeBorder(sky.opacity(presented || pressed ? 1 : 0.4)) }
                .opacity(enabled ? 1 : 0.45)
                .frame(width: compact ? 44 : 88, height: 44)
                .contentShape(Rectangle())
        }
    }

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
        let compact = UIDevice.current.userInterfaceIdiom == .phone || widthClass == .compact
        Button {
            model.player.pause()
            options = Options(model: model)
        } label: {
            HStack(spacing: compact ? 4 : 6) {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 15, weight: .medium))
                if !compact {
                    Text("Edit")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color(red: 0.94, green: 0.96, blue: 0.99))
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                }
                Image(systemName: options == nil ? "chevron.down" : "chevron.up")
                    .font(.system(size: 9, weight: .bold))
            }
        }
        .buttonStyle(TriggerStyle(presented: options != nil, compact: compact))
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
        let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: count)
        let slate = Color(red: 0.106, green: 0.118, blue: 0.149)
        let sky = Color(red: 0.49, green: 0.75, blue: 1)
        let muted = Color(red: 0.66, green: 0.71, blue: 0.80)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "film")
                    .foregroundStyle(sky).frame(width: 18).accessibilityHidden(true)
                Text("Edit clips").accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button { options = nil } label: {
                    Image(systemName: "xmark")
                        .foregroundStyle(muted)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close clip editing")
            }
            .font(.subheadline.weight(.semibold))
            .padding(.leading, 14)
            .padding(.trailing, 4)
            .frame(minHeight: 46)
            .background(Color.white.opacity(0.04))
            Divider()
            ScrollView {
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(menu.commands) { action in
                        let enabled = menu.enabled.contains(action.id)
                        Button {
                            if action.id == "media.paste" && model.canPasteClips {
                                confirming = true
                            } else {
                                choose(action.id)
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: commandIcon(action))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(enabled ? sky : muted)
                                    .frame(width: 20)
                                Text(action.title)
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(enabled ? Color.primary : muted)
                                    .multilineTextAlignment(.leading)
                            }
                            .opacity(enabled ? 1 : 0.66)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(CommandTile())
                        .accessibilityLabel(action.title)
                        .accessibilityHint(action.summary)
                        .accessibilityIdentifier("clips.\(action.id)")
                        .disabled(!enabled)
                    }
                }
                .padding(14)
                Divider()
                Label("Paste Insert shifts later clips to make room.", systemImage: "arrow.right.to.line")
                    .font(.caption)
                    .foregroundStyle(muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(slate)
        .presentationBackground(slate)
        .alert("Paste copied clips?", isPresented: $confirming) {
            Button("Paste Insert") { choose("edit.pasteInsert") }
            Button("Overwrite", role: .destructive) { choose("edit.paste") }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Overwrite replaces overlapping clips at the playhead. Paste Insert keeps them and moves them later.")
        }
    }

    private func commandIcon(_ action: EditorAction) -> String {
        switch action.id {
        case "edit.pasteInsert": return "arrow.right.to.line"
        case "edit.selectAll": return "checkmark.square"
        case "edit.ungroup": return "square.dashed"
        default: return action.symbol
        }
    }

    private struct CommandTile: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            let shape = RoundedRectangle(cornerRadius: 5)
            let card = Color(red: 0.137, green: 0.153, blue: 0.196)
            return configuration.label
                .background(configuration.isPressed ? Color(red: 0.13, green: 0.23, blue: 0.34) : card, in: shape)
                .overlay { shape.strokeBorder(Color.white.opacity(0.10)) }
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
