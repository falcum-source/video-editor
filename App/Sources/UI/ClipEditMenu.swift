import Combine
import EditorCore
import UIKit
import SwiftUI

struct ClipEditMenu: View {
    @ObservedObject var model: EditorModel
    @State private var options: Options?
    @State private var pending: String?
    @State private var confirming = false
    @State private var running = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.scenePhase) private var phase
    @State private var pasteAvailable = false
    let inline: Bool
    let wide: Bool
    let showsTitles: Bool
    let compactActions: Bool

    private var expanded: Bool { inline && typeSize <= .large }
    private let quick = ["edit.cut", "edit.copy", "media.paste", "edit.duplicate"]
    private let selection = ["edit.selectAll", "edit.group", "edit.ungroup"]

    private struct Options: Identifiable {
        let id = UUID()
        let commands: [EditorAction]
        let enabled: Set<String>

        @MainActor
        init(model: EditorModel, ids: [String]) {
            commands = ids.compactMap { model.action($0) }
            enabled = Set(commands.filter { $0.isEnabled(model) }.map(\.id))
        }
    }

    private var available: Bool {
        model.isOpen && !model.isImporting && !model.isDragging && !model.isRecordingVoiceOver
            && !model.exporter.isExporting && !running
    }

    var body: some View {
        HStack(spacing: 0) {
            if expanded {
                ForEach(quick, id: \.self) { id in
                    if let action = model.action(id) {
                        Button {
                            model.player.pause()
                            if id == "media.paste" && model.canPasteClips {
                                confirming = true
                            } else {
                                perform(id)
                            }
                        } label: {
                            Group {
                                if compactActions {
                                    Image(systemName: action.symbol).font(.system(size: 14, weight: .medium))
                                } else {
                                    Label(action.title, systemImage: action.symbol)
                                        .labelStyle(.titleAndIcon)
                                        .font(.caption)
                                        .padding(.horizontal, 10)
                                }
                            }
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .accessibilityLabel(action.title)
                        .help(action.title)
                        .accessibilityHint(action.summary)
                        .accessibilityIdentifier("clips.\(id)")
                        .disabled(id == "media.paste" ? !pasteAvailable : !action.isEnabled(model))
                    }
                }
            }
            Button {
                model.player.pause()
                var ids = expanded ? selection : quick + selection
                if let clip = model.selectedClip {
                    ids.append("sequence.nest")
                    if model.isCompoundClip(clip.id) {
                        ids.append(contentsOf: ["sequence.open", "sequence.unnest"])
                    }
                }
                options = Options(model: model, ids: ids)
            } label: {
                let layout = wide ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(spacing: 3))
                layout {
                    if compactActions && !expanded {
                        Text("Clips").font(.caption.weight(.medium))
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    } else {
                        Image(systemName: expanded ? "ellipsis" : "rectangle.stack")
                            .font(.system(size: wide ? 14 : 16, weight: .medium))
                        if showsTitles && !expanded {
                            Text("Clips").font(wide ? .caption : .caption2)
                        }
                    }
                }
                .foregroundStyle(options == nil ? Color.primary : Studio.sky)
                .padding(.horizontal, compactActions ? 0 : (wide ? 10 : 2))
                .frame(minWidth: compactActions && !expanded ? TimelineToolStrip.clips : 44, minHeight: 44)
                .background(options == nil ? Color.clear : Studio.sky.opacity(0.14), in: .rect(cornerRadius: 5))
                .contentShape(Rectangle())
            }
            .accessibilityLabel(expanded ? "More clip actions" : "Clip actions")
            .accessibilityHint(expanded ? "Select all, group or ungroup." : "Cut, copy, paste, duplicate and group clips.")
            .accessibilityIdentifier("timeline.edit")
            .popover(item: $options) { menu in
                let height: CGFloat = menu.commands.count <= 3 ? 226 : typeSize.isAccessibilitySize ? 530 : 345
                let hasTools = model.highlightMedia(nil) != nil || menu.commands.count > 7
                let panelHeight = hasTools ? max(height, 404) : height
                NavigationStack {
                    commands(menu).toolbar(.hidden, for: .navigationBar)
                }
                    .frame(idealWidth: hasTools || menu.commands.count > 3 ? 370 : 260, idealHeight: panelHeight)
                    .presentationCompactAdaptation(.sheet)
                    .presentationDetents(verticalSizeClass == .compact || typeSize.isAccessibilitySize
                                         ? [.large] : [.height(panelHeight), .large])
                    .onDisappear(perform: runPending)
                    .preferredColorScheme(.dark)
            }
        }
        .buttonStyle(.plain)
        .disabled(!available)
        // The clipboard can change in another app without changing this project.
        .onAppear { refreshPaste() }
        .onChange(of: expanded) { _, _ in refreshPaste() }
        .onChange(of: phase) { _, phase in if phase == .active { refreshPaste() } }
        .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in refreshPaste() }
        .alert("Paste copied clips?", isPresented: $confirming) {
            Button("Insert") { perform("edit.pasteInsert") }
            Button("Overwrite", role: .destructive) { perform("edit.paste") }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Insert moves later clips to make room. Overwrite replaces overlapping clips at the playhead.")
        }
    }

    private func refreshPaste() {
        if expanded { pasteAvailable = model.canPaste }
    }

    private func commands(_ menu: Options) -> some View {
        let count = typeSize.isAccessibilitySize || menu.commands.count <= 3 ? 1 : 2
        let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: count)
        let slate = Color(red: 0.106, green: 0.118, blue: 0.149)
        let sky = Color(red: 0.49, green: 0.75, blue: 1)
        let muted = Color(red: 0.66, green: 0.71, blue: 0.80)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.stack")
                    .foregroundStyle(sky).frame(width: 18).accessibilityHidden(true)
                Text("Clip actions").accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button { options = nil } label: {
                    Image(systemName: "xmark")
                        .foregroundStyle(muted)
                        .frame(width: 48, height: 48).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close clip actions")
            }
            .font(.subheadline.weight(.semibold))
            .padding(.leading, 14)
            .padding(.trailing, 12)
            .frame(minHeight: 48)
            .padding(.top, verticalSizeClass == .compact ? 12 : 0)
            .background(Color.white.opacity(0.04))
            Divider()
            ScrollView {
                if model.selectedClipIDs.count == 1, let clip = model.selectedClip {
                    ClipAppearanceControls(model: model, clip: clip)
                        .id(clip.id)
                        .padding(.horizontal, 14)
                        .padding(.top, 10)
                }
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(menu.commands) { action in
                        let enabled = menu.enabled.contains(action.id)
                        Button {
                            choose(action.id)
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
                if let clip = model.selectedClip, let original = model.project.mediaItem(clip.mediaID),
                   original.kind != .title, original.kind != .adjustment {
                    Divider()
                    NavigationLink {
                        ReplacementSources(model: model, clip: clip, original: original) { options = nil }
                    } label: {
                        Label("Replace with clip", systemImage: "arrow.triangle.2.circlepath")
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }
                    .font(.subheadline)
                    .foregroundStyle(sky)
                    .padding(.horizontal, 14)
                    .accessibilityIdentifier("clips.replace")
                }
                if let clip = model.selectedClip, model.highlightMedia(nil) != nil {
                    Divider()
                    VStack(spacing: 0) {
                        if let sound = model.soundClip(of: clip.id) {
                            StreamPicker(model: model, clip: sound) { options = nil }
                        }
                        if let music = model.remixClip {
                            NavigationLink {
                                MusicLengthPanel(model: model, clip: music, progress: model.audioAnalysis) {
                                    options = nil
                                }
                            } label: {
                                Label("Remix to length", systemImage: "music.note")
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            }
                            .accessibilityIdentifier("clips.remix")
                        }
                        NavigationLink {
                            HighlightPanel(model: model, clip: clip, progress: model.highlightProgress) {
                                options = nil
                            }
                        } label: {
                            Label("Find highlights", systemImage: "sparkles")
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                        .accessibilityIdentifier("clips.highlights")
                    }
                    .font(.subheadline)
                    .foregroundStyle(sky)
                    .padding(.horizontal, 14)
                }
                if menu.commands.count > 3 {
                    Divider()
                    Text("Cut moves the selection to the clipboard. Split keeps both pieces on the timeline.")
                        .font(.caption).foregroundStyle(muted)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(slate)
        .presentationBackground(slate)
    }

    private func commandIcon(_ action: EditorAction) -> String {
        switch action.id {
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
        if id == "media.paste" && model.canPasteClips {
            confirming = true
        } else {
            perform(id)
        }
    }

    private func perform(_ id: String) {
        guard available else { return }
        running = true
        // Let the menu close first so the editor can present an import or locked-track error.
        Task { @MainActor in
            defer { running = false; refreshPaste() }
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
