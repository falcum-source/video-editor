import EditorCore
import SwiftUI

struct EditorView: View {
    @ObservedObject var model: EditorModel
    let showProjects: () -> Void
    @Environment(\.scenePhase) private var phase

    private enum Tab: String {
        case project = "Project", timeline = "Timeline", effects = "Effects", controls = "Effect Controls"
    }

    private enum Panel: String {
        case browser, monitor, sequence
    }

    @State private var tab = Tab.project
    @AppStorage("workspace.timelineFirst") private var timelineFirst = false
    @AppStorage("workspace.browserRight") private var browserRight = false
    @AppStorage("workspace.monitorPercent") private var monitorPercent = 50
    @AppStorage("workspace.browserPercent") private var browserPercent = 42

    @State private var browsePhotos = true
    @State private var compactBrowser: Bool?

    private var showBrowser: Bool {
        (tab == .timeline || tab == .project) && (compactBrowser ?? model.project.isEmpty)
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let horizontal = size.width > size.height
            let sideBySide = horizontal && size.width >= 565 && UIDevice.current.userInterfaceIdiom == .phone
            let docked = horizontal && UIDevice.current.userInterfaceIdiom == .pad && size.width >= 720
            let layout = sideBySide ? AnyLayout(HStackLayout(spacing: 3)) : AnyLayout(VStackLayout(spacing: 3))
            let width = min(max(280, size.width * CGFloat(monitorPercent) / 100), max(280, size.width - 289))
            let height = size.height * CGFloat(monitorPercent) / 100

            layout {
                ForEach(timelineFirst ? [true, false] : [false, true], id: \.self) { timeline in
                    if timeline {
                        sequence(docked: docked, compact: sideBySide, horizontal: horizontal)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .dropDestination(for: String.self) { items, _ in move(items, to: .sequence) }
                    } else {
                        HStack(spacing: 3) {
                            ForEach(docked ? [!browserRight, browserRight] : [false], id: \.self) { browser in
                                if browser {
                                    VStack(spacing: 0) {
                                        tabs(first: .project)
                                        if tab == .effects || tab == .controls {
                                            effects
                                        } else {
                                            mediaList
                                        }
                                    }
                                    .frame(width: size.width * CGFloat(browserPercent) / 100)
                                    .dropDestination(for: String.self) { items, _ in move(items, to: .browser) }
                                } else {
                                    VStack(spacing: 0) {
                                        if !docked && showBrowser {
                                            mediaList
                                        } else {
                                            if !sideBySide {
                                                panelHeader("Program · \(model.project.name)", note: resolution, panel: .monitor)
                                            }
                                            preview
                                        }
                                        EditorTransport(model: model, player: model.player)
                                            .frame(height: sideBySide ? 44 : 48)
                                    }
                                    .dropDestination(for: String.self) { items, _ in move(items, to: .monitor) }
                                }
                            }
                        }
                        .frame(width: sideBySide ? width : nil, height: sideBySide ? nil : height)
                    }
                }
            }
            .background(Color(uiColor: .secondarySystemBackground))
        }
        .background(Color.black.ignoresSafeArea())
        .overlay(alignment: .topTrailing) {
            if model.isImporting {
                MediaImportProgress(progress: model.galleryImport)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .onReceive(model.player.$isPlaying) { playing in
            if playing { compactBrowser = false }
        }
        .preferredColorScheme(.dark)
        .task { await model.open() }
        .onDisappear { model.close() }
        .onChange(of: phase) { _, value in
            if value == .background { model.close() }
        }
        .alert("Destinova Studio", isPresented: Binding(
            get: { model.message != nil },
            set: { if !$0 { model.message = nil } }
        )) {
            Button("OK") { model.message = nil }
        } message: {
            Text(model.message ?? "")
        }
    }

    private var resolution: String {
        let settings = model.project.settings
        return "\(settings.width) × \(settings.height)"
    }

    private func timecode(_ time: EditorCore.Time) -> String {
        model.project.settings.frameRate.timecode(time)
    }

    private func move(_ items: [String], to destination: Panel) -> Bool {
        guard items.count == 1, let source = Panel(rawValue: items[0]), source != destination else { return false }
        if source == .sequence || destination == .sequence {
            timelineFirst.toggle()
        } else {
            browserRight.toggle()
        }
        return true
    }

    private func panelHeader(_ title: String, note: String, panel: Panel) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .draggable(panel.rawValue)
                .accessibilityLabel("Move \(title)")
                .accessibilityHint("Drag onto another panel or use the Layout menu.")
            Text(title)
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 36)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Color.accentColor).frame(height: 2)
                }
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            Text(note).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .padding(.trailing, 10)
    }

    private var effects: some View {
        EditorEffects(model: model, controls: tab == .controls) { tab = .controls }
    }

    private func tabs(first: Tab) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach([first, .effects, .controls], id: \.self) { item in
                    let active = tab == item || (item == first && (tab == .project || tab == .timeline))
                    Button {
                        tab = item
                    } label: {
                        Text(item.rawValue)
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 8)
                            .frame(minWidth: 44, minHeight: 44)
                            .overlay(alignment: .bottom) {
                                if active { Rectangle().fill(Color.accentColor).frame(height: 2) }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
        }
        .frame(height: 44)
    }

    private func sequence(docked: Bool, compact: Bool, horizontal: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if docked {
                    panelHeader("Sequence", note: timecode(model.project.duration), panel: .sequence)
                } else {
                    tabs(first: .timeline)
                }
                if !docked {
                    Button {
                        compactBrowser = !showBrowser
                        tab = .timeline
                    } label: {
                        Image(systemName: showBrowser ? "play.rectangle" : "photo.on.rectangle")
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(showBrowser ? "Show preview" : "Show media browser")
                }
                layoutMenu(docked: docked, horizontal: horizontal)
            }
            if !docked && (tab == .effects || tab == .controls) {
                effects
            } else {
                EditorTools(model: model, showsTitles: !compact)
                    .frame(height: compact ? 44 : 56)
                    .background(Color(uiColor: .tertiarySystemBackground))
                EditorTimeline(model: model)
            }
        }
    }

    private func layoutMenu(docked: Bool, horizontal: Bool) -> some View {
        Menu {
            Button("Projects", systemImage: "folder", action: showProjects)
                .disabled(model.isImporting || !model.isOpen || model.exporter.isExporting)
            Divider()
            Toggle(horizontal && !docked ? "Timeline on left" : "Timeline on top", isOn: $timelineFirst)
            Picker("Preview size", selection: $monitorPercent) {
                ForEach([40, 50, 60], id: \.self) { Text("\($0)%").tag($0) }
            }
            if docked {
                Toggle("Browser on right", isOn: $browserRight)
                Picker("Browser width", selection: $browserPercent) {
                    ForEach([36, 42, 48], id: \.self) { Text("\($0)%").tag($0) }
                }
            }
            Button("Restore layout") {
                timelineFirst = false
                browserRight = false
                monitorPercent = 50
                browserPercent = 42
            }
        } label: {
            Image(systemName: "rectangle.3.group").frame(width: 44, height: 44)
        }
        .accessibilityLabel("Layout")
    }

    private var preview: some View {
        ZStack {
            Color.black
            if !model.isOpen {
                ProgressView("Opening project…")
            } else if model.project.isEmpty {
                Label("Add media to begin", systemImage: "film")
                    .foregroundStyle(.secondary)
            } else {
                model.editorPreview
                    .aspectRatio(CGFloat(model.project.settings.width) /
                                 CGFloat(model.project.settings.height), contentMode: .fit)
                    .accessibilityLabel("Video preview")
            }
        }
        .clipped()
    }

    private var mediaList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Image(systemName: "line.3.horizontal")
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .draggable(Panel.browser.rawValue)
                    .accessibilityLabel("Move media browser")
                ForEach([true, false], id: \.self) { photos in
                    Button { browsePhotos = photos } label: {
                        Text(photos ? "Gallery" : "Project media")
                            .font(.footnote.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
                            .background(browsePhotos == photos ? Color.accentColor.opacity(0.18) : Color.clear)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(browsePhotos == photos ? .isSelected : [])
                }
            }
            Divider()
            if browsePhotos {
                PhotoBrowser(model: model)
            } else {
                projectGrid
            }
        }
        .background(Color(uiColor: .secondarySystemBackground))
    }

    private var projectGrid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 10)], spacing: 12) {
                ForEach(model.project.media) { item in
                    Button { model.place(item.id) } label: {
                        MediaTile(model: model, item: item)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Add \(item.name) at playhead")
                    .disabled(!model.isOpen)
                }
            }
            .padding(10)
        }
    }
}
