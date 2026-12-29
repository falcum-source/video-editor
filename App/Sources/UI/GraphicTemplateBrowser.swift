import EditorCore
import SwiftUI

struct GraphicTemplateBrowser: View {
    @ObservedObject var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    private enum Collection: Hashable {
        case all, favorites, creators, category(TemplateCategory)
    }

    @AppStorage(TemplateFavorites.key) private var saved = ""
    @State private var path: [TemplateEntry] = []
    @State private var collection = Collection.all
    @State private var query = ""
    @FocusState private var searching: Bool

    private var templates: [GraphicTemplate] {
        switch collection {
        case .creators: return []
        case .favorites:
            let favorites = TemplateFavorites(saved)
            return EditorModel.searchTemplates(query).filter { favorites.contains(.graphic($0)) }
        case .all: return EditorModel.searchTemplates(query)
        case .category(let category):
            return query.isEmpty ? EditorModel.graphicTemplates(in: category)
                : EditorModel.searchTemplates(query, in: category)
        }
    }

    private var creators: [CreatorPreset] {
        if case .category = collection { return [] }
        let words = query.split(whereSeparator: \.isWhitespace)
        let favorites = TemplateFavorites(saved)
        return CreatorPreset.allCases.filter { preset in
            if collection == .favorites && !favorites.contains(.creator(preset)) { return false }
            let tags = ([preset.title] + preset.labels).joined(separator: " ")
            return words.allSatisfy { tags.localizedCaseInsensitiveContains(String($0)) }
        }
    }

    private func tab(_ title: String, _ choice: Collection) -> some View {
        let active = collection == choice
        return Button {
            searching = false
            collection = choice
        } label: {
            WorkspaceTab(title: title, selected: active)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var filters: some View {
        VStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    tab("All", .all)
                    tab("Favorites", .favorites)
                    tab("Creators", .creators)
                    ForEach(EditorModel.templateCategories, id: \.self) { category in
                        tab(category.title, .category(category))
                    }
                }
            }
            .background { WorkspaceStrip() }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search templates", text: $query)
                    .focused($searching)
                    .submitLabel(.search)
                    .onSubmit { searching = false }
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .frame(minHeight: 44)
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Clear template search")
                }
            }
            .padding(.leading, 10)
            .background(Color.white.opacity(0.06), in: .rect(cornerRadius: 5))
        }
        .padding(.horizontal, 12)
    }

    var body: some View {
        NavigationStack(path: $path) {
            let results = templates
            let extras = creators
            VStack(spacing: 0) {
                filters
                ScrollView {
                    if results.isEmpty && extras.isEmpty {
                        if collection == .favorites && query.isEmpty {
                            ContentUnavailableView("No favorites yet", systemImage: "star",
                                                   description: Text("Open a template and tap its star to save it here."))
                        } else {
                            ContentUnavailableView.search(text: query)
                        }
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 144), spacing: 10)], spacing: 10) {
                        ForEach(results, id: \.self) { template in
                            NavigationLink(value: TemplateEntry.graphic(template)) {
                                card(.graphic(template)) {
                                    TemplateSample(model: model, template: template, options: .defaults(for: template))
                                        .aspectRatio(2, contentMode: .fit)
                                }
                            }
                            .accessibilityLabel(template.title)
                        }
                        ForEach(extras, id: \.self) { preset in
                            NavigationLink(value: TemplateEntry.creator(preset)) {
                                card(.creator(preset)) {
                                    CreatorPreview(design: CreatorDesign(preset: preset), seconds: 5, animated: false)
                                }
                            }
                            .accessibilityLabel(preset.title)
                            .accessibilityIdentifier("creator.\(preset.rawValue)")
                        }
                    }
                    .buttonStyle(.plain)
                    .padding(12)
                }
                .id(collection)
                .scrollDismissesKeyboard(.interactively)
            }
            .background(WorkspaceStrip.surface)
            // The navigation path remains valid if a star is removed while editing.
            .navigationDestination(for: TemplateEntry.self) { entry in
                destination(entry)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) { star(entry) }
                    }
            }
            .navigationTitle("Graphic templates")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder private func destination(_ entry: TemplateEntry) -> some View {
        switch entry {
        case .graphic(let template):
            TemplateSettings(model: model, template: template) { dismiss() }
        case .creator(let preset):
            CreatorSettings(model: model, preset: preset) { dismiss() }
        }
    }

    private func star(_ entry: TemplateEntry) -> some View {
        let favorite = TemplateFavorites(saved).contains(entry)
        return Button {
            saved = TemplateFavorites(saved).toggling(entry)
        } label: {
            Image(systemName: favorite ? "star.fill" : "star")
                .foregroundStyle(favorite ? Color.yellow : Studio.sky)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(favorite ? "Remove from favorites" : "Add to favorites")
        .accessibilityIdentifier("template.favorite")
    }

    private func card(_ entry: TemplateEntry, @ViewBuilder sample: () -> some View) -> some View {
        VStack(spacing: 0) {
            sample()
            HStack(spacing: 6) {
                Text(entry.title).font(.caption.weight(.semibold))
                Spacer(minLength: 0)
                if TemplateFavorites(saved).contains(entry) {
                    Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow)
                } else {
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(10)
        }
        .background(Color(red: 0.137, green: 0.153, blue: 0.196))
        .clipped()
        .overlay { Rectangle().strokeBorder(WorkspaceStrip.edge) }
    }
}

private struct TemplateSettings: View {
    @ObservedObject var model: EditorModel
    let template: GraphicTemplate
    let close: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var options: TemplateOptions
    @FocusState private var editingField: String?
    @State private var seconds: Int
    @State private var toEnd: Bool
    @State private var nest = false
    @State private var failure: String?

    init(model: EditorModel, template: GraphicTemplate, close: @escaping () -> Void) {
        self.model = model
        self.template = template
        self.close = close
        _options = State(initialValue: .defaults(for: template))
        _seconds = State(initialValue: Int((template.defaultDuration ?? Project.stillDuration).seconds))
        let start = model.project.settings.frameRate.snap(model.player.time)
        _toEnd = State(initialValue: template.defaultDuration == nil && start < model.project.duration)
    }

    var body: some View {
        GeometryReader { area in
            let sideBySide = area.size.width >= 640 && !typeSize.isAccessibilitySize
            let layout = sideBySide ? AnyLayout(HStackLayout(spacing: 1)) : AnyLayout(VStackLayout(spacing: 0))
            let height = previewHeight(area.size.height)
            layout {
                monitor
                    .frame(maxWidth: sideBySide ? area.size.width * 0.45 : .infinity,
                           maxHeight: sideBySide ? .infinity : height)
                    .background(Color.black)
                    .clipped()
                    .allowsHitTesting(sideBySide || height > 0)
                    .accessibilityHidden(!sideBySide && height == 0)
                controls
            }
        }
        .background(WorkspaceStrip.surface)
        .navigationTitle(template.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Add") { add() }
                    .accessibilityLabel("Add template")
                    .disabled(!model.isOpen || model.isImporting || needsMoreTime)
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { editingField = nil }
            }
        }
    }

    private func previewHeight(_ available: CGFloat) -> CGFloat {
        // Release space to the form when a keyboard covers a short window.
        guard available >= 225 else { return 0 }
        return min(260, min(available * 0.39, available - 170))
    }

    private var length: EditorCore.Time {
        TemplatePlayback.duration(duration, rate: model.project.settings.frameRate, at: model.player.time,
                                  end: model.project.duration)
    }

    private var needsMoreTime: Bool {
        TemplatePlacementCheck.needsMoreTime(template, options: options,
                                             settings: model.project.settings, duration: length)
    }

    private var monitor: some View {
        let settings = model.project.settings
        let aspect = CGFloat(settings.width) / CGFloat(max(1, settings.height))
        return TemplateMonitor(model: model, template: template, options: options, duration: length, aspect: aspect)
    }

    private var controls: some View {
        Form {
            Section {
                fields
                if template != .subscribeButton && template != .liveBadge {
                    ColorPicker("Accent colour", selection: tint(secondary: false), supportsOpacity: false)
                }
                if [.scoreboard, .subscribeButton, .liveBadge, .lowerThirdNeon, .lowerThirdSplit,
                    .webcamNeon, .punchTitle, .victoryBanner].contains(template) {
                    ColorPicker("Secondary colour", selection: tint(secondary: true))
                }
            }
            .listRowBackground(Color(red: 0.137, green: 0.153, blue: 0.196))
            Section("At the playhead") {
                if template.defaultDuration == nil {
                    Toggle("To end of sequence", isOn: $toEnd)
                        .disabled(!canUseSequenceEnd)
                    if needsMoreTime {
                        Text("Only one frame remains. Turn off “To end of sequence” or move the playhead earlier to see this animation.")
                            .font(.footnote).foregroundStyle(Studio.gold)
                    } else if toEnd && canUseSequenceEnd {
                        LabeledContent("Duration", value: model.project.settings.frameRate.timecode(length))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                if !toEnd || !canUseSequenceEnd {
                    Stepper("Duration · \(seconds) s", value: $seconds, in: 1...600)
                }
                Toggle("Keep together as one clip", isOn: $nest)
                if let failure { Text(failure).foregroundStyle(.orange) }
            }
            .listRowBackground(Color(red: 0.137, green: 0.153, blue: 0.196))
        }
        .formStyle(.grouped)
        .listSectionSpacing(.compact)
        .scrollContentBackground(.hidden)
        .background(WorkspaceStrip.surface)
        .environment(\.defaultMinListRowHeight, 44)
        .scrollDismissesKeyboard(.interactively)
    }

    @ViewBuilder private var fields: some View {
        ForEach(template.fields) { field in
            let value = Binding<String>(
                get: { options[field: field.id] ?? field.defaultValue },
                set: { options[field: field.id] = $0 }
            )
            let stacked = typeSize > .large || field.multiline
            let row = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
                              : AnyLayout(HStackLayout(spacing: 8))
            row {
                Text(field.title)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)
                HStack(spacing: 4) {
                    TextField(field.title, text: value, prompt: Text("Add text"), axis: field.multiline ? .vertical : .horizontal)
                        .focused($editingField, equals: field.id)
                        .multilineTextAlignment(stacked ? .leading : .trailing)
                        .lineLimit(field.multiline ? 1...6 : 1...1)
                        .frame(minWidth: 72, maxWidth: .infinity, minHeight: 44)
                        .accessibilityLabel(field.title)
                        .accessibilityIdentifier("template.field.\(field.id)")
                    // Clear a default before the keyboard shrinks the list.
                    // Keep the text field and its button independently reachable.
                    if !value.wrappedValue.isEmpty {
                        Button {
                            value.wrappedValue = ""
                            editingField = field.id
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                                .dynamicTypeSize(...DynamicTypeSize.accessibility3)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear \(field.title)")
                        .accessibilityIdentifier("template.clear.\(field.id)")
                    }
                }
            }
            .accessibilityElement(children: .contain)
        }
        if template != .progressBar {
            Picker("Font", selection: $options.fontName) {
                ForEach(TitleFont.choices) { font in
                    Text(font.name).font(.custom(font.postScriptName, size: 16)).tag(font.postScriptName)
                }
            }
        }
    }

    private func tint(secondary: Bool) -> Binding<Color> {
        Binding(get: {
            (secondary ? options.secondary ?? template.defaultSecondary : options.accent).captionColor
        }, set: { color in
            let value = color.resolve(in: EnvironmentValues())
            let rgba = RGBA(Double(value.red), Double(value.green), Double(value.blue), Double(value.opacity))
            if secondary { options.secondary = rgba } else { options.accent = rgba }
        })
    }

    private var canUseSequenceEnd: Bool {
        model.project.settings.frameRate.snap(model.player.time) < model.project.duration
    }

    private var duration: EditorCore.Time? {
        toEnd && canUseSequenceEnd ? nil : EditorCore.Time(seconds: Double(seconds))
    }

    private func add() {
        editingField = nil
        guard !needsMoreTime else { return }
        guard model.addTemplate(template, options: options, duration: length, nest: nest) else {
            failure = model.message ?? "Couldn’t add the template here."
            model.message = nil
            return
        }
        close()
    }
}

/// Only this view advances during preview. The form, project and gallery remain at rest.
private struct TemplateMonitor: View {
    let model: EditorModel
    let template: GraphicTemplate
    let options: TemplateOptions
    let duration: EditorCore.Time
    let aspect: CGFloat

    @Environment(\.scenePhase) private var scenePhase
    @State private var playback = TemplatePlayback()
    @State private var backdrop: TemplateBackdrop = .dusk
    @State private var guides = false
    @State private var loop = false
    @State private var speed = 1.0

    var body: some View {
        let timing = TemplatePlayback.Timing(duration: duration, speed: speed)
        VStack(spacing: 0) {
            TemplateSample(model: model, template: template, options: options, duration: duration, cropped: false,
                           progress: playback.progress, backdrop: backdrop)
                .overlay { if guides { TemplateSafeArea() } }
                .aspectRatio(aspect, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
            HStack(spacing: 6) {
                Button { playback.toggle() } label: {
                    Image(systemName: playback.playing ? "pause.fill" : "play.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(WorkspaceStrip.surface)
                        .frame(width: 30, height: 30)
                        .background(Studio.sky, in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(playback.playing ? "Pause template preview" : "Play template preview")
                .accessibilityIdentifier("template.play")
                Slider(value: Binding(get: { playback.progress }, set: { playback.scrub($0) }), in: 0...1)
                    .frame(minHeight: 44)
                    .accessibilityLabel("Template preview position")
                    .accessibilityValue(timecode)
                    .accessibilityIdentifier("template.position")
                VStack(spacing: 1) {
                    Text(timecode).font(.caption.monospacedDigit()).foregroundStyle(Studio.sky)
                        .accessibilityHidden(true)
                    if let effective = timing.adjustedSpeed {
                        Text("Preview \(effective, specifier: "%.2f")×")
                            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                .minimumScaleFactor(0.65).lineLimit(1)
                .frame(maxWidth: 96)
                previewMenu
            }
            .background(WorkspaceStrip.surface)
        }
        .onChange(of: duration) { _, _ in playback = TemplatePlayback() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active, playback.playing { playback.toggle() }
        }
        .onDisappear { if playback.playing { playback.toggle() } }
        .task(id: playback.playing ? timing.seconds : 0) {
            guard playback.playing else { return }
            let start = playback.progress
            let began = ProcessInfo.processInfo.systemUptime
            while playback.playing && !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: TemplatePlayback.Timing.tickNanoseconds) } catch { return }
                guard !Task.isCancelled, scenePhase == .active else { return }
                playback.advance(from: start, elapsed: ProcessInfo.processInfo.systemUptime - began,
                                 length: timing.seconds, loop: loop)
            }
        }
    }

    private var previewMenu: some View {
        Menu {
            Section("Preview only") {
                Picker("Backdrop", selection: $backdrop) {
                    ForEach(TemplateBackdrop.allCases, id: \.self) { item in
                        Text(item.title).tag(item)
                    }
                }
                Toggle("Safe area", isOn: $guides)
                Toggle("Loop", isOn: $loop)
                Picker("Preview speed", selection: $speed) {
                    Text("0.25×").tag(0.25)
                    Text("0.5×").tag(0.5)
                    Text("1×").tag(1.0)
                    Text("2×").tag(2.0)
                }
            }
            Section {
                Button("Previous frame", systemImage: "backward.frame") { step(-1) }
                Button("Next frame", systemImage: "forward.frame") { step(1) }
            }
        } label: {
            Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("Preview options")
        .accessibilityIdentifier("template.previewOptions")
    }

    private func step(_ count: Int) {
        playback.step(count, duration: duration, rate: model.project.settings.frameRate)
    }

    private var timecode: String {
        let rate = model.project.settings.frameRate
        let position = min(duration - rate.frame, rate.floor(duration.scaled(by: playback.progress)))
        return rate.timecode(position)
    }
}
