import EditorCore
import SwiftUI
import UniformTypeIdentifiers

struct CommandPalette: View {
    @ObservedObject var model: EditorModel
    @ObservedObject private var shortcuts: ShortcutSettings
    let paste: ([NSItemProvider]) -> Void
    let run: (String, ActionArgument?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var highlight: String?
    @State private var category: ActionCategory?
    @State private var prompt: EditorAction?
    @FocusState private var searching: Bool

    init(model: EditorModel, input: EditorAction? = nil, paste: @escaping ([NSItemProvider]) -> Void,
         run: @escaping (String, ActionArgument?) -> Void) {
        self.model = model
        _shortcuts = ObservedObject(wrappedValue: model.shortcuts)
        _prompt = State(initialValue: input)
        self.paste = paste
        self.run = run
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 8) {
                if let prompt {
                    CommandInput(model: model, action: prompt, back: { self.prompt = nil }) { argument in
                        choose(prompt, argument)
                    }
                } else {
                    filters
                    results
                }
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(PaletteColour.panel.ignoresSafeArea())
            .navigationTitle("Command Palette")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }.frame(minHeight: 44)
                        .keyboardShortcut(prompt == nil ? .cancelAction : nil)
                }
            }
        }
        .accessibilityAction(.escape) {
            if prompt != nil { prompt = nil } else { dismiss() }
        }
        .preferredColorScheme(.dark)
    }

    private var filters: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search commands", text: $query)
                    .focused($searching)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit(submitSearch)
                    .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                        guard searching, press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty
                        else { return .ignored }
                        return navigate(forward: press.key == .downArrow) ? .handled : .ignored
                    }
                    .frame(minHeight: 44)
                    .accessibilityLabel("Search commands")
                    .accessibilityHint("Use the up and down arrows to choose a command, then press Return.")
                    .accessibilityIdentifier("commands.search")
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.leading, 10)
            .background(PaletteColour.card, in: RoundedRectangle(cornerRadius: 5))
            Menu {
                Button("All commands") { category = nil }
                ForEach(ActionCategory.allCases, id: \.self) { item in
                    Button(item.title) { category = item }
                }
            } label: {
                Label(category?.title ?? "All", systemImage: "line.3.horizontal.decrease")
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .frame(minWidth: 44, minHeight: 44)
                    .foregroundStyle(PaletteColour.sky)
                    .background(PaletteColour.card, in: RoundedRectangle(cornerRadius: 5))
            }
            .accessibilityLabel("Command category")
            .accessibilityValue(category?.title ?? "All commands")
        }
        .onAppear { searching = true }
        .onChange(of: query) { _, _ in highlight = nil }
        .onChange(of: category) { _, _ in highlight = nil }
    }

    private var matches: [EditorAction] {
        model.searchActions(query).filter {
            $0.id != "view.commandPalette" && (category == nil || $0.category == category)
        }
    }

    private func navigate(forward: Bool) -> Bool {
        // System Paste requires its own PasteButton. Moving the highlight cannot
        // stand in for the user's tap to grant access to the clipboard.
        let options = matches
        let delta = forward ? 1 : -1
        var index = options.firstIndex { $0.id == highlight } ?? (forward ? -1 : 0)
        for _ in options.indices {
            index = (index + delta + options.count) % options.count
            let action = options[index]
            if action.id != "media.paste", Self.available(action, in: model) {
                highlight = action.id
                return true
            }
        }
        return false
    }

    private func submitSearch() {
        let results = matches
        if let highlight, let action = results.first(where: { $0.id == highlight }) {
            activate(action)
        } else if highlight == nil, !query.isEmpty, results.count == 1, let action = results.first,
                  action.parameter?.required == true || action.effect == .interface {
            // Return alone may open a unique prompt or interface. Edits require
            // an explicit row choice, even when only one result remains.
            activate(action)
        } else {
            searching = false
        }
    }

    private var results: some View {
        let actions = matches
        return ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 3) {
                    if actions.isEmpty {
                        ContentUnavailableView("No matching commands", systemImage: "magnifyingglass",
                                               description: Text("Try another search or choose All commands."))
                    }
                    ForEach(actions) { action in
                        row(action).id(action.id)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: highlight) { _, id in
                if let id { scroll.scrollTo(id, anchor: .center) }
            }
            .id(query)
            .id(category)
        }
    }

    private func activate(_ action: EditorAction) {
        guard action.id != "media.paste", Self.available(action, in: model) else { return }
        searching = false
        highlight = nil
        if action.parameter?.required == true { prompt = action }
        else { choose(action, nil) }
    }

    @ViewBuilder private func row(_ action: EditorAction) -> some View {
        let shortcut = shortcuts.shortcut(for: action.id)?.display
        let info = [subtitle(action), shortcut].compactMap { $0 }.joined(separator: ", ")
        if action.id == "media.paste" {
            // Let the system offer the paste and hand us its providers, without a second clipboard read.
            HStack(spacing: 10) {
                details(action, shortcut: shortcut)
                    .accessibilityHidden(true)
                PasteButton(supportedContentTypes: EditorModel.acceptedMediaTypes) { providers in
                    searching = false
                    model.player.pause()
                    paste(providers)
                }
                .labelStyle(.iconOnly)
                .controlSize(.large)
                .frame(minWidth: 44, minHeight: 44)
                .disabled(!model.isOpen || model.isImporting)
                .accessibilityLabel(action.title)
                .accessibilityValue(info)
                .accessibilityHint(action.summary)
                .accessibilityIdentifier("command.\(action.id)")
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(PaletteColour.card, in: RoundedRectangle(cornerRadius: 5))
        } else {
            let enabled = Self.available(action, in: model)
            let needsInput = action.parameter?.required == true
            let preview = action.id == "transcript.removeFillers"
            let attributes = action.id == "edit.pasteAttributes" || action.id == "edit.removeAttributes"
            Button {
                activate(action)
            } label: {
                HStack(spacing: 10) {
                    details(action, shortcut: shortcut)
                    if needsInput || preview || attributes {
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(PaletteColour.card, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .overlay {
                if highlight == action.id {
                    RoundedRectangle(cornerRadius: 5).strokeBorder(PaletteColour.sky, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityAddTraits(highlight == action.id ? .isSelected : [])
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.48)
            .accessibilityLabel(action.title)
            .accessibilityValue(info)
            .accessibilityHint(preview ? "Preview cuts before removing fillers." : action.summary)
            .accessibilityIdentifier("command.\(action.id)")
        }
    }

    private func subtitle(_ action: EditorAction) -> String {
        switch action.id {
        case "media.paste": "Media · Clips or media"
        case "edit.paste": "Edit · Overwrite at playhead"
        case "edit.pasteInsert": "Edit · Shift later clips"
        case "transcript.removeFillers": "Transcript · Preview cuts"
        default: action.category.title
        }
    }

    private func details(_ action: EditorAction, shortcut: String?) -> some View {
        HStack(spacing: 10) {
            Image(systemName: action.symbol)
                .foregroundStyle(PaletteColour.sky)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(action.title).font(.subheadline.weight(.medium))
                Text(subtitle(action))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let shortcut {
                Text(shortcut)
                    .font(.footnote.monospaced())
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(PaletteColour.panel, in: RoundedRectangle(cornerRadius: 4))
            }
        }
    }

    static func available(_ action: EditorAction, in model: EditorModel) -> Bool {
        guard let parameter = action.parameter, parameter.required else { return action.isEnabled(model) }
        // A missing required argument always fails. Check the context with a valid value before offering the prompt.
        switch parameter.kind {
        case .media:
            // Probe one suitable source, rather than re-scanning the entire
            // project for each item while filtering or navigating results.
            let candidate: UUID?
            switch action.id {
            case "media.replaceEverywhere":
                guard let source = model.selectedClip?.mediaID else { return false }
                candidate = model.project.media.first { $0.id != source }?.id
            case "clip.replaceWithMedia":
                // A clip can use another marked range of its own source.
                candidate = model.selectedClip?.mediaID
            default:
                candidate = model.project.media.first?.id
            }
            guard let candidate else { return false }
            return action.isEnabled(model, argument: .id(candidate))
        case .time: return action.isEnabled(model, argument: .time(.zero))
        case .number: return action.isEnabled(model, argument: .number(1))
        default: return false
        }
    }

    private func choose(_ action: EditorAction, _ argument: ActionArgument?) {
        guard model.canPerform(actionID: action.id, argument: argument) else { return }
        // The presenter closes this sheet and runs the command after the keyboard has gone.
        run(action.id, argument)
    }
}

private enum PaletteColour {
    static let panel = Color(red: 0.106, green: 0.118, blue: 0.149)
    static let card = Color(red: 0.15, green: 0.17, blue: 0.21)
    static let sky = Color(red: 0.49, green: 0.75, blue: 1)
}

private struct CommandInput: View {
    @ObservedObject var model: EditorModel
    let action: EditorAction
    let back: () -> Void
    let submit: (ActionArgument) -> Void

    @State private var input = ""
    @State private var paused: Time?
    @State private var media: UUID?
    @FocusState private var typing: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Button(action: back) {
                    Label("Commands", systemImage: "chevron.left").frame(minHeight: 44)
                }
                .keyboardShortcut(.cancelAction)
                Label(action.title, systemImage: action.symbol).font(.headline)
                Text(action.summary).font(.subheadline).foregroundStyle(.secondary)
                if action.parameter?.kind == .media {
                    let excluded = action.id == "media.replaceEverywhere" ? model.selectedClip?.mediaID : nil
                    Picker("Media", selection: $media) {
                        Text("Choose media").tag(nil as UUID?)
                        ForEach(model.project.media.filter { $0.id != excluded }) { item in
                            Text(item.name).tag(Optional(item.id))
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(minHeight: 44)
                } else {
                    numberField
                }
                Button(action: submitInput) {
                    Text("Run").fontWeight(.semibold)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(PaletteColour.panel)
                        .background(PaletteColour.sky, in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .disabled(argument == nil)
                .opacity(argument == nil ? 0.45 : 1)
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func submitInput() {
        guard let argument else { return }
        typing = false
        submit(argument)
    }

    private var numberField: some View {
        let time = action.parameter?.kind == .time
        let label = time ? "Seconds, timecode or frames" : "Speed multiplier"
        return VStack(alignment: .leading, spacing: 6) {
            TextField(label, text: $input)
                .keyboardType(time ? .numbersAndPunctuation : .decimalPad)
                .focused($typing)
                .onSubmit(submitInput)
                .padding(.horizontal, 10)
                .frame(minHeight: 44)
                .background(PaletteColour.card, in: RoundedRectangle(cornerRadius: 5))
                .accessibilityLabel(label)
                .accessibilityIdentifier("commands.argument")
                .onAppear {
                    if time && paused == nil {
                        model.player.pause()
                        paused = model.player.time
                    }
                    typing = true
                }
            if time {
                let rate = model.project.settings.frameRate
                if input.isEmpty {
                    Text("Seconds · HH:MM:SS:FF · 42f · +5f or -5f")
                } else {
                    switch destination {
                    case .success(let time):
                        Text("Go to \(rate.timecode(time))").monospacedDigit()
                    case .failure(let issue):
                        Text(issue.rawValue).foregroundStyle(Studio.gold)
                    }
                }
                Text("Timeline end · \(rate.timecode(model.project.duration))").monospacedDigit()
            } else if let min = action.parameter?.minimum, let max = action.parameter?.maximum {
                Text("\(min.formatted())× to \(max.formatted())× · 1× is normal speed")
            }
        }
        .font(.subheadline)
    }

    private var destination: Result<Time, TimelineAddress.Issue> {
        TimelineAddress(rate: model.project.settings.frameRate, duration: model.project.duration,
                        origin: paused ?? model.player.time).read(input, unit: .seconds)
    }

    private var argument: ActionArgument? {
        let value: ActionArgument
        if action.parameter?.kind == .media {
            guard let media else { return nil }
            value = .id(media)
        } else if action.parameter?.kind == .time {
            guard let time = try? destination.get() else { return nil }
            value = .time(time)
        } else {
            let text = input.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
            guard let number = Double(text), number.isFinite else { return nil }
            value = .number(number)
        }
        return action.isEnabled(model, argument: value) ? value : nil
    }
}
