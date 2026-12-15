import EditorCore
import SwiftUI

struct EditorView: View {
    @ObservedObject var model: EditorModel
    let showProjects: () -> Void
    @Environment(\.scenePhase) private var phase

    @State private var showVoiceOver = false

    private enum Tab: String {
        case project = "Project", timeline = "Timeline", effects = "Effects", controls = "Effect Controls"
    }

    private enum Panel: String {
        case browser, monitor, sequence
    }

    @State private var activeMask: UUID?
    @State private var tab = Tab.project
    @State private var cut: TransitionCut?
    @AppStorage("workspace.splitEffects") private var splitEffects = false
    @AppStorage("workspace.timelineFirst") private var timelineFirst = false
    @AppStorage("workspace.browserRight") private var browserRight = false
    @AppStorage("workspace.monitorPercent") private var monitorPercent = 50
    @AppStorage("workspace.dockEffects") private var dockEffects = true
    @AppStorage("workspace.browserPercent") private var browserPercent = 42

    @AppStorage("workspace.panelArrangement") private var dockData = Data()
    @State private var browsePhotos = true
    @State private var compactBrowser: Bool?
    @State private var showPlaybackStats = false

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
            let separate = docked && dockEffects && (tab == .effects || tab == .controls)
            let browserWidth = size.width * CGFloat(browserPercent) / 100
            let sideWidth = min(max(208, browserWidth * 0.595), (size.width - 286) / 2)

            let standard = layout {
                ForEach(timelineFirst ? [true, false] : [false, true], id: \.self) { timeline in
                    if timeline {
                        sequence(docked: docked, compact: sideBySide, horizontal: horizontal)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Studio.panel)
                            .dropDestination(for: String.self) { items, _ in move(items, to: .sequence) }
                    } else {
                        HStack(spacing: 3) {
                            if separate && browserRight { inspector(width: sideWidth) }
                            ForEach(docked ? [!browserRight, browserRight] : [false], id: \.self) { browser in
                                if browser {
                                    VStack(spacing: 0) {
                                        tabs(first: .project, separate: separate)
                                        if tab == .effects || tab == .controls {
                                            effectsPanel(controls: !separate && tab == .controls, paired: separate)
                                        } else {
                                            mediaList
                                        }
                                    }
                                    .background(Studio.panel)
                                    .frame(width: separate ? sideWidth : browserWidth)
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
                                    .background(Studio.panel)
                                    .dropDestination(for: String.self) { items, _ in move(items, to: .monitor) }
                                }
                            }
                            if separate && !browserRight { inspector(width: sideWidth) }
                        }
                        .frame(width: sideBySide ? width : nil, height: sideBySide ? nil : height)
                    }
                }
            }
            .background(Studio.canvas)
            .allowsHitTesting(!showVoiceOver)
            .accessibilityHidden(showVoiceOver)

            let canvas = PanelLayout(size: size, rowFraction: CGFloat(monitorPercent) / 100,
                                     sideFraction: CGFloat(browserPercent) / 168, timelineFirst: timelineFirst)
            Group {
                if docked && !dockData.isEmpty && !showVoiceOver {
                    workspace(canvas)
                } else {
                    standard
                }
            }
            .modifier(PanelDragSurface(enabled: docked && !showVoiceOver, layout: canvas,
                                       initial: startingPanels(separate: separate),
                                       standardWidth: dockData.isEmpty ? (separate ? sideWidth : browserWidth) : nil,
                                       commit: { arrangement = $0 }))
            .overlay {
                // Leave the preview playing and keep the timeline's scroll and zoom underneath.
                if showVoiceOver {
                    let edge: Alignment = sideBySide ? (timelineFirst ? .leading : .trailing) : (timelineFirst ? .top : .bottom)
                    VoiceOverPanel(model: model) { showVoiceOver = false }
                        .frame(width: sideBySide ? max(0, size.width - width - 3) : nil,
                               height: sideBySide ? nil : max(0, size.height - height - 3))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edge)
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .overlay(alignment: .topTrailing) {
            if model.isImporting {
                MediaImportProgress(progress: model.pasteProgress.isRunning ? model.pasteProgress : model.galleryImport)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: browserRight) { _, right in
            guard !dockData.isEmpty else { return }
            arrangement.move(.project, to: right ? .right : .left, swap: true)
        }
        .onReceive(model.player.$isPlaying) { playing in
            if playing { compactBrowser = false }
        }
        .preferredColorScheme(.dark)
        .sheet(item: $cut) { cut in
            CutPicker(model: model, clipID: cut.id)
        }
        .environment(\.editingMask, $activeMask)
        .onChange(of: model.selection) { _, _ in activeMask = nil }
        .task { await model.open() }
        .onDisappear { model.close() }
        .onChange(of: phase) { _, value in
            if value == .background {
                showVoiceOver = false
                model.close()
            }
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

    private var arrangement: PanelArrangement {
        get { (try? JSONDecoder().decode(PanelArrangement.self, from: dockData)) ?? PanelArrangement() }
        nonmutating set { dockData = (try? JSONEncoder().encode(newValue)) ?? Data() }
    }

    private func startingPanels(separate: Bool) -> PanelArrangement {
        guard dockData.isEmpty else { return arrangement }
        var panels = PanelArrangement()
        let browser: PanelDock = browserRight ? .right : .left
        if browserRight {
            panels.move(.controls, to: .left)
            panels.move(.project, to: .right)
            panels.move(.effects, to: .right)
        }
        if !separate { panels.move(.controls, to: browser) }
        if tab == .controls && !separate { panels.reveal(.controls) }
        else { panels.reveal(tab == .effects || tab == .controls ? .effects : .project) }
        return panels
    }

    private func startDocking(floating: Bool) {
        var panels = startingPanels(separate: true)
        if floating { panels.float(.controls) }
        arrangement = panels
    }

    private func workspace(_ canvas: PanelLayout) -> some View {
        let binding = Binding(get: { arrangement }, set: { arrangement = $0 })
        return PanelWorkspace(arrangement: binding, layout: canvas, restore: restorePanels) { pane in
            switch pane {
            case .project:
                mediaList
            case .program:
                VStack(spacing: 0) {
                    panelHeader("Program · \(model.project.name)", note: resolution, panel: .monitor)
                        .modifier(PanelToolbar(scroll: true))
                        .padding(.trailing, arrangement.usesOriginalHeader(.program) ? 44 : 0)
                    preview
                    EditorTransport(model: model, player: model.player).frame(height: 48)
                }
            case .sequence:
                sequence(docked: true, compact: false, horizontal: true)
            case .effects, .controls:
                let separate = arrangement.floating || arrangement.dock(of: .controls) != arrangement.dock(of: .effects)
                EditorEffects(model: model, controls: pane == .controls, paired: separate) {
                    arrangement.reveal(.controls)
                }
            }
        }
    }

    private func restorePanels() {
        dockData = Data()
        tab = .project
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
            Image(systemName: "circle.grid.2x2.fill")
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .modifier(PanelTabDrag(pane: panel == .monitor ? .program : .sequence, fallback: panel.rawValue))
                .accessibilityLabel("Move \(title)")
                .accessibilityHint("Drag onto another panel or use the Layout menu.")
            if panel == .monitor {
                Button(action: showProjects) {
                    Image(systemName: "house").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Back to projects")
                .disabled(cannotLeaveProject)
            }
            Text(title)
                .font(.footnote.weight(.semibold))
                .frame(minHeight: 36)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Studio.sky).frame(height: 2)
                }
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            if panel == .monitor {
                PreviewQualityMenu(model: model, showStats: $showPlaybackStats, resolution: note)
                    .layoutPriority(1)
            } else {
                Text(note).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .padding(.trailing, 10)
    }

    private func effectsPanel(controls: Bool, paired: Bool = false) -> some View {
        EditorEffects(model: model, controls: controls, paired: paired) {
            if !paired { tab = .controls }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Studio.panel)
    }

    private func inspector(width: CGFloat) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text("Effect Controls").font(.caption.bold()).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button {
                    dockEffects = false
                    tab = .effects
                } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Combine effects tabs")
            }
            .modifier(PanelTabDrag(pane: .controls))
            .padding(.leading, 12)
            .overlay(alignment: .bottom) { Rectangle().fill(Studio.sky).frame(height: 2) }
            effectsPanel(controls: true, paired: true)
        }
        .background(Studio.panel)
        .frame(width: width)
    }

    private var mobileEffects: some View {
        GeometryReader { area in
            let stacked = area.size.width < 402
            let layout = stacked ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            layout {
                ForEach([false, true], id: \.self) { controls in
                    if controls { Divider() }
                    VStack(spacing: 0) {
                        Text(controls ? "Effect Controls" : "Effects")
                            .font(.caption.bold()).foregroundStyle(Studio.sky)
                            .accessibilityAddTraits(.isHeader)
                        effectsPanel(controls: controls, paired: true)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private func tabs(first: Tab, separate: Bool = false) -> some View {
        let items: [Tab] = separate ? [first, .effects] : [first, .effects, .controls]
        return GeometryReader { area in
            let narrow = area.size.width < 225 && !separate
            HStack(spacing: 0) {
                ForEach(items, id: \.self) { item in
                    let paired = separate || (first == .timeline && splitEffects)
                    let selectedEffect = tab == .effects || tab == .controls
                    let active = item == first ? !selectedEffect : tab == item || (paired && selectedEffect)
                    Button {
                        tab = item
                    } label: {
                        Group {
                            if narrow && item != .effects {
                                Image(systemName: item == .controls ? "slider.horizontal.3" : "rectangle.stack")
                            } else {
                                Text(item.rawValue)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                            }
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(active ? Color.white : Studio.muted)
                        .padding(.horizontal, narrow ? 3 : 8)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(active ? Studio.card : Color.clear)
                        .overlay(alignment: .bottom) {
                            if active { Rectangle().fill(Studio.sky).frame(height: 2) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.rawValue)
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .modifier(PanelTabDrag(pane: first == .project ? EditorPane(rawValue: item.rawValue) : nil))
                }
            }
        }
        .frame(height: 44)
        .overlay(alignment: .bottom) { Divider() }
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
                if docked { AutoCaptionButton(model: model, showsLabel: true) }
                if let clip = model.selectedClip, let location = model.project.locate(clip.id),
                   !model.project.tracks[location.track].locked {
                    ClipLinkAction(model: model, clip: clip, compact: true)
                }
                layoutMenu(docked: docked, horizontal: horizontal, compact: compact)
            }
            .modifier(PanelToolbar(scroll: docked && !dockData.isEmpty))
            .padding(.trailing, docked && !dockData.isEmpty && arrangement.usesOriginalHeader(.sequence) ? 44 : 0)
            if !docked && (tab == .effects || tab == .controls) {
                if splitEffects {
                    mobileEffects
                } else {
                    effectsPanel(controls: tab == .controls)
                }
            } else {
                EditorTools(model: model, showsTitles: !compact, docked: docked, openVoiceOver: { showVoiceOver = true })
                    .frame(height: compact ? 44 : 56)
                    .background(Color(uiColor: .tertiarySystemBackground))
                EditorTimeline(model: model) { cut = TransitionCut(id: $0) }
            }
        }
    }

    private var cannotLeaveProject: Bool {
        model.isImporting || !model.isOpen || model.exporter.isExporting || model.isRecordingVoiceOver
    }

    private func layoutMenu(docked: Bool, horizontal: Bool, compact: Bool) -> some View {
        Menu {
            if docked {
                if dockData.isEmpty {
                    Button("Arrange panels", systemImage: "square.grid.2x2") { startDocking(floating: false) }
                } else {
                    Button("Use standard panels") { restorePanels() }
                    if !arrangement.windows.isEmpty {
                        Button("Dock all panels") {
                            var panels = arrangement
                            for window in panels.windows { panels.dock(window) }
                            arrangement = panels
                        }
                    }
                }
                if !dockData.isEmpty && arrangement.floating {
                    Button("Dock Effect Controls") { arrangement.dock(.controls) }
                } else {
                    Button("Float Effect Controls", systemImage: "rectangle.on.rectangle") { startDocking(floating: true) }
                }
            }
            Button("Projects", systemImage: "folder", action: showProjects)
                .disabled(cannotLeaveProject)
            Divider()
            Toggle("Show both effects panels", isOn: Binding(
                get: { docked ? dockEffects : splitEffects },
                set: { enabled in
                    if docked { dockEffects = enabled } else { splitEffects = enabled }
                    if enabled { tab = .effects }
                }
            ))
            .disabled(docked && !dockData.isEmpty)
            Toggle(horizontal && !docked ? "Timeline on left" : "Timeline on top", isOn: $timelineFirst)
            PictureFitMenu(title: "Fit for new clips", fit: model.project.settings.defaultFit,
                           select: model.setDefaultFit)
            if !docked && (compact || showBrowser) {
                PreviewQualityMenu(model: model, showStats: $showPlaybackStats, resolution: nil)
            }
            Picker("Preview size", selection: $monitorPercent) {
                ForEach([40, 50, 60], id: \.self) { Text("\($0)%").tag($0) }
            }
            if docked {
                Toggle("Browser on right", isOn: $browserRight)
                let separate = dockEffects && (tab == .effects || tab == .controls)
                Picker(separate ? "Side panel size" : "Browser width", selection: $browserPercent) {
                    ForEach([36, 42, 48], id: \.self) { value in
                        let label = value == 36 ? "Small" : (value == 42 ? "Medium" : "Large")
                        Text(separate ? label : "\(value)%").tag(value)
                    }
                }
            }
            Button("Restore layout") {
                splitEffects = false
                dockEffects = true
                timelineFirst = false
                browserRight = false
                monitorPercent = 50
                browserPercent = 42
                dockData = Data()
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
                    .overlay {
                        if let activeMask {
                            MaskOverlay(model: model, player: model.player, maskID: activeMask)
                        } else {
                            MotionOverlay(model: model, player: model.player)
                        }
                    }
            }
        }
        .modifier(MediaDropTarget(model: model))
        .clipped()
        .overlay(alignment: .topLeading) {
            if showPlaybackStats && model.isOpen && !model.project.isEmpty {
                PlaybackStatsOverlay(model: model)
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
    }

    private var mediaList: some View {
        browserContent.modifier(MediaDropTarget(model: model))
    }

    private func mediaTab(photos: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            Text(photos ? "Gallery" : "Project media")
                .font(.footnote.weight(.semibold))
                .fixedSize()
            Image(systemName: photos ? "photo.on.rectangle" : "film.stack")
        }
    }

    private var browserContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Image(systemName: "circle.grid.2x2.fill")
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .modifier(PanelTabDrag(pane: .project, fallback: Panel.browser.rawValue))
                    .accessibilityLabel("Move media browser")
                ForEach([true, false], id: \.self) { photos in
                    Button { browsePhotos = photos } label: {
                        mediaTab(photos: photos)
                            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
                            .background(browsePhotos == photos ? Studio.sky.opacity(0.18) : Color.clear)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(photos ? "Gallery" : "Project media")
                    .accessibilityAddTraits(browsePhotos == photos ? .isSelected : [])
                }
                MediaPasteButton(model: model, identifier: "browser.paste")
            }
            Divider()
            if browsePhotos {
                PhotoBrowser(model: model)
            } else {
                projectGrid
            }
        }
        .background(Studio.panel)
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
