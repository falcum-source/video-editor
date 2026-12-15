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
            // Choose the device layout before reserving space for the fixed project bar.
            let horizontal = geometry.size.width > geometry.size.height
            let size = CGSize(width: geometry.size.width, height: max(0, geometry.size.height - 44))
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
                        sequence(docked: docked, compact: sideBySide)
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
                                                panelHeader("Program", note: resolution, panel: .monitor)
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
            .padding(.top, 44)
            .overlay(alignment: .top) {
                projectBar(docked: docked, horizontal: horizontal, compact: sideBySide)
                    .disabled(showVoiceOver)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .overlay(alignment: .topTrailing) {
            if model.isImporting {
                MediaImportProgress(progress: model.pasteProgress.isRunning ? model.pasteProgress : model.galleryImport)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                    .padding(8)
                    .padding(.top, 44)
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
                    panelHeader("Program", note: resolution, panel: .monitor, arranged: true)
                        .modifier(PanelToolbar(scroll: true))
                        .padding(.trailing, arrangement.usesOriginalHeader(.program) ? 44 : 0)
                    preview
                    EditorTransport(model: model, player: model.player).frame(height: 48)
                }
            case .sequence:
                sequence(docked: true, compact: false)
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

    private func projectBar(docked: Bool, horizontal: Bool, compact: Bool) -> some View {
        HStack(spacing: 6) {
            Button(action: showProjects) {
                Image(systemName: "house")
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Back to projects")
            .disabled(cannotLeaveProject)
            Divider().frame(height: 18)
            Text(model.project.name)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.leading, 5)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            AutoCaptionButton(model: model, showsLabel: docked)
            Divider().frame(height: 18)
            layoutMenu(docked: docked, horizontal: horizontal, compact: compact)
        }
        .tint(Studio.sky)
        .frame(height: 44)
        .background(Studio.canvas)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func panelHeader(_ title: String, note: String, panel: Panel, arranged: Bool = false) -> some View {
        let pane: EditorPane = panel == .monitor ? .program : .sequence
        // Sequence only uses this header in the docked layout. Program also appears on phones.
        let movable = dockData.isEmpty || (panel == .monitor && !arranged) || arrangement.usesOriginalHeader(pane)
        return HStack(spacing: 4) {
            if movable {
                WorkspaceTab(title: title, selected: true)
                    .modifier(PanelTabDrag(pane: pane, fallback: panel.rawValue))
                    .accessibilityLabel("Move \(title)")
                    .accessibilityHint("Drag onto another panel or use the Layout menu.")
                    .accessibilityAddTraits(.isHeader)
            }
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
            HStack(spacing: 0) {
                WorkspaceTab(title: "Effect Controls", selected: true)
                    .modifier(PanelTabDrag(pane: .controls))
                    .accessibilityHint("Drag to move this panel.")
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button {
                    dockEffects = false
                    tab = .effects
                } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Combine effects tabs")
            }
            .background(Studio.canvas)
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
            let movable = first == .project
            let narrow = area.size.width < (movable ? 274 : 228) && !separate
            HStack(spacing: 0) {
                ForEach(items, id: \.self) { item in
                    let paired = separate || (first == .timeline && splitEffects)
                    let selectedEffect = tab == .effects || tab == .controls
                    let active = item == first ? !selectedEffect : tab == item || (paired && selectedEffect)
                    Button {
                        tab = item
                    } label: {
                        let symbol = item == .effects ? "sparkles" : (item == .controls ? "slider.horizontal.3" : "rectangle.stack")
                        let iconOnly = narrow && (item != .effects || area.size.width < 160)
                        WorkspaceTab(title: item.rawValue, selected: active, movable: movable,
                                     compactSymbol: iconOnly ? symbol : nil)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.rawValue)
                    .accessibilityHint(movable ? "Drag to a divider to insert, a tab bar to group or a panel to swap." : "")
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .modifier(PanelTabDrag(pane: first == .project ? EditorPane(rawValue: item.rawValue) : nil))
                }
            }
        }
        .frame(height: 44)
        .background(Studio.canvas)
    }

    private func sequence(docked: Bool, compact: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if docked {
                    panelHeader("Sequence", note: timecode(model.project.duration), panel: .sequence)
                } else {
                    GeometryReader { area in
                        if area.size.width < 132 {
                            // On narrow phone panels keep all three tabs reachable beside the fixed tools.
                            ScrollView(.horizontal, showsIndicators: false) {
                                tabs(first: .timeline).frame(width: 300)
                            }
                        } else {
                            tabs(first: .timeline)
                        }
                    }
                    .frame(height: 44)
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
                if let clip = model.selectedClip, let location = model.project.locate(clip.id),
                   !model.project.tracks[location.track].locked {
                    ClipLinkAction(model: model, clip: clip, compact: true)
                }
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
                EditorTools(model: model, showsTitles: !compact, openVoiceOver: { showVoiceOver = true })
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
        let selected = browsePhotos == photos
        return ViewThatFits(in: .horizontal) {
            Text(photos ? "Gallery" : "Project media").fixedSize()
            Image(systemName: photos ? "photo.on.rectangle" : "film.stack")
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(selected ? Color.white : Studio.muted)
        .padding(.horizontal, 7)
        .frame(height: 28)
        .background(selected ? Studio.header : Color.clear, in: .rect(cornerRadius: 4))
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }

    private var browserContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                ForEach([true, false], id: \.self) { photos in
                    Button { browsePhotos = photos } label: {
                        mediaTab(photos: photos)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(photos ? "Gallery" : "Project media")
                    .accessibilityAddTraits(browsePhotos == photos ? .isSelected : [])
                }
                Spacer(minLength: 0)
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
