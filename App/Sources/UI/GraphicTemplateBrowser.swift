import EditorCore
import SwiftUI

struct GraphicTemplateBrowser: View {
    @ObservedObject var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    private enum Collection: Hashable {
        case all, creators, category(TemplateCategory)
    }

    @State private var collection = Collection.all
    @State private var query = ""
    @FocusState private var searching: Bool

    private var templates: [GraphicTemplate] {
        switch collection {
        case .creators: return []
        case .all: return EditorModel.searchTemplates(query)
        case .category(let category):
            return query.isEmpty ? EditorModel.graphicTemplates(in: category)
                : EditorModel.searchTemplates(query, in: category)
        }
    }

    private var creators: [CreatorPreset] {
        if case .category = collection { return [] }
        let words = query.split(whereSeparator: \.isWhitespace)
        return CreatorPreset.allCases.filter { preset in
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
        NavigationStack {
            let results = templates
            let extras = creators
            VStack(spacing: 0) {
                filters
                ScrollView {
                    if results.isEmpty && extras.isEmpty {
                        ContentUnavailableView.search(text: query)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 144), spacing: 10)], spacing: 10) {
                        ForEach(results, id: \.self) { template in
                            NavigationLink {
                                TemplateSettings(model: model, template: template) { dismiss() }
                            } label: {
                                card(template.title) {
                                    TemplateSample(model: model, template: template, options: .defaults(for: template))
                                        .aspectRatio(2, contentMode: .fit)
                                }
                            }
                            .accessibilityLabel(template.title)
                        }
                        ForEach(extras, id: \.self) { preset in
                            NavigationLink {
                                CreatorSettings(model: model, preset: preset) { dismiss() }
                            } label: {
                                card(preset.title) {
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
            .navigationTitle("Graphic templates")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private func card(_ title: String, @ViewBuilder sample: () -> some View) -> some View {
        VStack(spacing: 0) {
            sample()
            HStack {
                Text(title).font(.caption.weight(.semibold))
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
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
        _toEnd = State(initialValue: template.defaultDuration == nil)
    }

    var body: some View {
        let settings = model.project.settings
        let aspect = CGFloat(settings.width) / CGFloat(max(1, settings.height))
        Form {
            Section {
                let length = TemplatePlayback.duration(duration, rate: settings.frameRate, at: model.player.time,
                                                       end: model.project.duration)
                TemplateMonitor(model: model, template: template, options: options, duration: length, aspect: aspect)
                    .listRowInsets(EdgeInsets())
            }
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
                    Toggle("To end of sequence (at least 5 s)", isOn: $toEnd)
                }
                if !toEnd {
                    Stepper("Duration · \(seconds) s", value: $seconds, in: 1...600)
                }
                Toggle("Keep together as one clip", isOn: $nest)
                if let failure { Text(failure).foregroundStyle(.orange) }
            }
            .listRowBackground(Color(red: 0.137, green: 0.153, blue: 0.196))
        }
        .scrollContentBackground(.hidden)
        .background(Color(red: 0.106, green: 0.118, blue: 0.149))
        .environment(\.defaultMinListRowHeight, 44)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(template.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Add") { add() }
                    .accessibilityLabel("Add template")
                    .disabled(!model.isOpen || model.isImporting)
            }
        }
    }

    @ViewBuilder private var fields: some View {
        ForEach(template.fields) { field in
            let value = Binding<String>(
                get: { options[field: field.id] ?? field.defaultValue },
                set: { options[field: field.id] = $0 }
            )
            LabeledContent(field.title) {
                HStack(spacing: 4) {
                    TextField(field.title, text: value, axis: field.multiline ? .vertical : .horizontal)
                        .focused($editingField, equals: field.id)
                        .multilineTextAlignment(.trailing)
                        .lineLimit(field.multiline ? 1...6 : 1...1)
                        .frame(minHeight: 44)
                        .accessibilityLabel(field.title)
                        .accessibilityIdentifier("template.field.\(field.id)")
                    if editingField == field.id && !value.wrappedValue.isEmpty {
                        Button {
                            value.wrappedValue = ""
                            editingField = field.id
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Clear \(field.title)")
                        .accessibilityIdentifier("template.clear.\(field.id)")
                    }
                }
            }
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

    private var duration: EditorCore.Time? {
        toEnd ? nil : EditorCore.Time(seconds: Double(seconds))
    }

    private func add() {
        guard model.addTemplate(template, options: options, duration: duration, nest: nest) else {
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

    var body: some View {
        VStack(spacing: 0) {
            TemplateSample(model: model, template: template, options: options, duration: duration, cropped: false,
                           progress: playback.progress)
                .aspectRatio(aspect, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: 208)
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
                Text(timecode).font(.caption.monospacedDigit()).foregroundStyle(Studio.sky)
                    .minimumScaleFactor(0.65).lineLimit(1)
                    .accessibilityHidden(true)
            }
            .padding(.trailing, 10)
            .background(WorkspaceStrip.surface)
        }
        .onChange(of: duration) { _, _ in playback = TemplatePlayback() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active, playback.playing { playback.toggle() }
        }
        .onDisappear { if playback.playing { playback.toggle() } }
        .task(id: playback.playing) {
            guard playback.playing else { return }
            let start = playback.progress
            let began = ProcessInfo.processInfo.systemUptime
            while playback.playing && !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 66_666_667) } catch { return }
                guard !Task.isCancelled, scenePhase == .active else { return }
                playback.advance(from: start, elapsed: ProcessInfo.processInfo.systemUptime - began,
                                 length: duration.seconds)
            }
        }
    }

    private var timecode: String {
        let rate = model.project.settings.frameRate
        let position = min(duration - rate.frame, rate.floor(duration.scaled(by: playback.progress)))
        return rate.timecode(position)
    }
}
