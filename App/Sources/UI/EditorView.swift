import EditorCore
import SwiftUI

struct EditorView: View {
    @ObservedObject var model: EditorModel
    let showProjects: () -> Void
    let saveCopy: @MainActor () async throws -> Void
    @State private var homeRequest = false
    @EnvironmentObject private var controlWindows: EffectWindowStore
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @Environment(\.openWindow) private var openWindow
    @State private var controlWindowID = UUID()
    @State private var controlAnchor = EffectWindowAnchor()
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var phase

    @State private var showTranscript = false
    @State private var showCensor = false
    @State private var reviewCuts = false
    @State private var showVoiceOver = false
    @State private var showProjectSettings = false

    private typealias Tab = WorkspaceSelection
    @State private var showWorkspaces = false
    @State private var previousWorkspace: WorkspaceConfiguration?

    @StateObject private var timelineZoom = TimelineZoom()

    private enum Panel: String {
        case browser, monitor, sequence
    }

    @State private var inspectorTool: InspectorTool?
    @State private var activeMask: UUID?
    @State private var showRenderSettings = false
    // Remember navigation only after the user deliberately applies an iPad
    // workspace. Seed each editor once so another window cannot switch its tab.
    @AppStorage("workspace.appliedTab") private var appliedTab: String?
    @State private var sessionTab: Tab?
    private var tab: Tab {
        get { sessionTab ?? Tab.restored(appliedTab, from: savedPanels) }
        nonmutating set {
            sessionTab = newValue
            if appliedTab != nil { appliedTab = newValue.rawValue }
        }
    }
    @State private var showVersions = false
    @State private var showMixer = false
    @State private var splitHint: SplitHint?
    @State private var cut: TransitionCut?
    @State private var duckingTrack: Track?
    // Older versions saved the compact split separately. A pre-existing phone or portrait
    // setting must never opt an iPad into a third column on upgrade.
    @AppStorage("workspace.splitEffects") private var splitEffects = false
    @State private var effectInputPanel: Tab?
    @ScaledMetric(relativeTo: .caption) private var effectHeading: CGFloat = 16
    @AppStorage("workspace.explicitLandscapeSplit") private var requestedLandscapeSplit = false
    @AppStorage("workspace.timelineFirst") private var timelineFirst = false
    @AppStorage("workspace.browserRight") private var browserRight = false
    @AppStorage("workspace.monitorPercent") private var storedMonitorPercent = 50
    @AppStorage("workspace.browserPercent") private var storedBrowserPercent = 42

    private var monitorPercent: Int { WorkspaceConfiguration.restoredMonitor(storedMonitorPercent) }
    private var browserPercent: Int { WorkspaceConfiguration.restoredBrowser(storedBrowserPercent) }
    private var monitorSize: Binding<Int> {
        Binding(get: { monitorPercent }, set: { storedMonitorPercent = $0 })
    }
    private var browserSize: Binding<Int> {
        Binding(get: { browserPercent }, set: { storedBrowserPercent = $0 })
    }

    @AppStorage("workspace.panelArrangement") private var dockData = Data()
    @State private var sourceSession = WorkspaceSourceSession()
    @State private var panelReader = SavedPanelReader()
    private var savedPanels: SavedPanelReader.Snapshot { panelReader.read(dockData) }
    private var landscapeSplit: Bool { savedPanels.landscapeSplit(requested: requestedLandscapeSplit) }
    @State private var browsePhotos = true
    @State private var findingMedia = false
    @State private var commandSheet: EditorCommandSheet?
    @State private var showCaptions = false
    @State private var compactBrowser: Bool?
    @State private var compactSearchWidth: CGFloat?
    @State private var showPlaybackStats = false
    @State private var programGuides: Set<ProgramGuide> = []
    @State private var programInspection = ProgramInspection()

    private var coversSource: Bool {
        blocksSequenceCommands || showVoiceOver || showCaptions || commandSheet != nil
    }

    private var blocksSequenceCommands: Bool {
        showWorkspaces || showRenderSettings || showVersions || showTranscript || showMixer ||
            showProjectSettings || showCensor || reviewCuts || cut != nil || duckingTrack != nil
    }

    private var showBrowser: Bool {
        (tab == .timeline || tab == .project) && (compactBrowser ?? model.project.isEmpty)
    }

    var body: some View {
        GeometryReader { geometry in
            // Choose the device layout before reserving space for the fixed project bar.
            let device = UIDevice.current.userInterfaceIdiom
            let viewport = WorkspaceViewport(size: geometry.size, phone: device == .phone, pad: device == .pad,
                                             compactSearchWidth: compactSearchWidth)
            let size = CGSize(width: geometry.size.width, height: max(0, geometry.size.height - 44))
            let sideBySide = viewport == .phoneColumns
            let docked = viewport == .desktop
            let layout = sideBySide ? AnyLayout(HStackLayout(spacing: 3)) : AnyLayout(VStackLayout(spacing: 3))
            let canvas = PanelLayout(size: size, rowFraction: CGFloat(monitorPercent) / 100,
                                     sideFraction: CGFloat(browserPercent) / 168, timelineFirst: timelineFirst)
            let width = PanelSplit.phoneWidth(size, fraction: canvas.rowFraction)
            let height = PanelSplit.programHeight(size, fraction: canvas.rowFraction)
            // The browser and Program keep their columns when a different tab is selected.
            // Only a deliberate split or dock change adds a column.
            let separate = docked && landscapeSplit
            let browserWidth = size.width * CGFloat(browserPercent) / 100
            let sideWidth = PanelSplit.sideWidth(size, fraction: canvas.sideFraction)

            // The joined row needs space for a draggable tab, Link and zoom even
            // without a selected clip. Nested sequences also need a path menu.
            let joined = docked && size.width >= 1130 && typeSize <= .large && model.timelinePath.isEmpty
            let standard = layout {
                ForEach(timelineFirst ? [true, false] : [false, true], id: \.self) { timeline in
                    if timeline {
                        sequence(docked: docked, compact: sideBySide, joined: joined)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(WorkspaceStrip.surface)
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
                                    .background(WorkspaceStrip.surface)
                                    .frame(width: separate ? sideWidth : browserWidth)
                                    .dropDestination(for: String.self) { items, _ in move(items, to: .browser) }
                                } else {
                                    VStack(spacing: 0) {
                                        if !docked && showBrowser {
                                            mediaList.overlay(alignment: .top) { splitNotice }
                                        } else {
                                            if !sideBySide {
                                                panelHeader("Program", note: resolution, panel: .monitor)
                                                    .background { WorkspaceStrip() }
                                            }
                                            preview.overlay(alignment: .top) { splitNotice }
                                        }
                                        EditorTransport(model: model, player: model.player)
                                            .frame(height: sideBySide ? 44 : 48)
                                    }
                                    .background(WorkspaceStrip.surface)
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
            .overlay {
                if !model.isDragging && !showVoiceOver {
                    PanelDividers(layout: canvas, panels: nil, phoneColumns: sideBySide,
                                  left: docked && (separate || !browserRight), right: docked && (separate || browserRight),
                                  monitorPercent: monitorSize, browserPercent: browserSize)
                }
            }

            let arranged = docked && savedPanels.custom != nil
            Group {
                if arranged {
                    // A custom workspace can hide Program entirely.
                    workspace(canvas).overlay { splitNotice }
                } else {
                    standard
                }
            }
            .frame(width: size.width, height: size.height)
            .onReceive(model.interfaceRequests) { request in
                if let step = TimelineZoom.Step(actionID: request.actionID) {
                    zoomSequence(step, docked: docked, arranged: arranged)
                }
            }
            .onPreferenceChange(ProjectInputActive.self) { active in
                compactSearchWidth = active && viewport == .rows ? size.width : nil
            }
            .environment(\.effectDragSession, (docked || splitEffects) ? timelineZoom.mediaSession : nil)
            .allowsHitTesting(!showVoiceOver && !showWorkspaces)
            .accessibilityHidden(showVoiceOver || showWorkspaces)
            .modifier(PanelDragSurface(enabled: docked && !showVoiceOver && !showWorkspaces && !model.isDragging, layout: canvas,
                                       initial: startingPanels(separate: separate),
                                       standardWidth: savedPanels.custom == nil ? (separate ? sideWidth : browserWidth) : nil,
                                       commit: { arrangement = $0 }))
            .overlay {
                // Leave the preview playing and keep the timeline's scroll and zoom underneath.
                if showVoiceOver {
                    let frame = arranged ? canvas.recordingFrame(in: arrangement)
                                         : canvas.sequenceFrame(sideBySide: sideBySide)
                    VoiceOverPanel(model: model) { showVoiceOver = false }
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                }
            }
            .clipped()
            .overlay(alignment: .topTrailing) {
                if docked && showWorkspaces {
                    Color.black.opacity(0.18)
                        .onTapGesture { showWorkspaces = false }
                        .accessibilityHidden(true)
                    WorkspaceChooser(current: currentWorkspace, previous: previousWorkspace,
                                     apply: applyWorkspace, close: { showWorkspaces = false })
                        .padding(6)
                }
            }
            .onChange(of: arranged && arrangement.isVisible(.source)) { _, visible in
                if !visible { sourceSession.playback.stop() }
            }
            .onChange(of: docked) { _, available in if !available { showWorkspaces = false } }
            .padding(.top, 44)
            .overlay(alignment: .top) {
                projectBar(viewport, width: geometry.size.width)
                    .disabled(model.isDragging)
            }
        }
        .modifier(ClipAttributeRequests(model: model, blocked: showWorkspaces || showVoiceOver || cut != nil))
        .background(Color.black.ignoresSafeArea())
        .sheet(isPresented: $showRenderSettings) { RenderSettings(model: model) }
        .overlay(alignment: .topTrailing) {
            if model.isImporting {
                MediaImportProgress(progress: model.pasteProgress.isRunning ? model.pasteProgress : model.galleryImport)
                    .background(WorkspaceStrip.surface)
                    .overlay { Rectangle().strokeBorder(WorkspaceStrip.edge).allowsHitTesting(false) }
                    .padding(8)
                    .padding(.top, 44)
            }
        }
        .onChange(of: coversSource) { _, covered in if covered { sourceSession.playback.stop() } }
        .onChange(of: model.timelinePath) { _, _ in programInspection.choose(nil) }
        .onChange(of: model.project.isEmpty) { _, empty in
            if empty {
                programInspection.choose(nil)
            } else {
                // Bin inserts and quick imports can finish before SwiftUI redraws.
                compactBrowser = nil
            }
        }
        .onChange(of: activeMask) { _, mask in if mask != nil { programInspection.choose(nil) } }
        .onChange(of: homeRequest) { _, _ in
            sourceSession.playback.stop()
            showWorkspaces = false
        }
        .onReceive(model.player.$isPlaying) { playing in
            if playing { compactBrowser = false }
        }
        .onAppear {
            // A remembered inspector has nothing to edit in a new project.
            // Keep the user's saved tab for projects which already have clips.
            if sessionTab == nil { sessionTab = model.project.isEmpty && model.project.media.isEmpty ? .project : tab }
        }
        .background(controlAnchor.frame(width: 0, height: 0))
        .onDisappear { controlWindows.disconnect(controlWindowID) }
        .onChange(of: ObjectIdentifier(model)) { _, _ in
            controlWindows.disconnect(controlWindowID)
            sourceSession.playback.stop()
            sourceSession = WorkspaceSourceSession()
            controlWindowID = UUID()
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showProjectSettings) {
            ProjectSettingsSheet(model: model)
        }
        .sheet(item: $cut) { cut in
            CutPicker(model: model, clipID: cut.id)
        }
        .sheet(item: $duckingTrack) { track in
            AutoDuckSheet(model: model, music: track)
        }
        .environment(\.editingMask, $activeMask)
        .environmentObject(timelineZoom)
        .onChange(of: model.selection) { _, _ in activeMask = nil }
        .onReceive(model.interfaceRequests) { request in
            if request.actionID == "transcript.removeFillers" { reviewCuts = true }
            if request.actionID == "transcript.transcribe" { showTranscript = true }
            if request.actionID == "audio.autoCensor" {
                model.player.pause()
                showCensor = true
            }
        }
        .popover(isPresented: $showCensor) {
            AutoCensorPanel(model: model, store: model.transcripts)
        }
        .sheet(isPresented: $reviewCuts) {
            TranscriptCleanup(model: model, language: Locale.current.language.languageCode?.identifier ?? "en")
        }
        .sheet(isPresented: $showTranscript) {
            TranscriptPanel(model: model, store: model.transcripts, progress: model.transcriptProgress)
        }
        .task { await model.open() }
        .onChange(of: phase) { _, value in
            if value == .background {
                showVoiceOver = false
                model.close()
            }
        }
        .environment(\.inspectorTool, $inspectorTool)
        .onChange(of: model.selection) { _, _ in inspectorTool = nil }
        .alert("Destinova Studio", isPresented: Binding(
            get: { model.message != nil },
            set: { if !$0 { model.message = nil } }
        )) {
            Button("OK") { model.message = nil }
        } message: {
            Text(model.message ?? "")
        }
        .modifier(EditorCommands(model: model, sheet: $commandSheet, voiceOver: $showVoiceOver,
                                 captions: $showCaptions,
                                 blocked: blocksSequenceCommands || activeMask != nil || cannotLeaveProject))
        .modifier(ProjectExit(model: model, request: homeRequest, showProjects: showProjects))
        .modifier(ProjectSaveConflict(model: model, saveCopy: saveCopy))
    }

    private func zoomSequence(_ step: TimelineZoom.Step, docked: Bool, arranged: Bool) {
        guard !showVoiceOver, !showWorkspaces, !model.isDragging, model.project.duration > .zero else { return }
        if arranged {
            var next = arrangement
            if next.dock(of: .sequence).flatMap({ next.active($0) }) != .sequence {
                next.reveal(.sequence)
            }
            if next != arrangement { arrangement = next }
        } else if !docked {
            showTimeline()
        }
        model.player.pause()
        timelineZoom.request(step, in: model)
    }

    private func showTimeline(browser: Bool? = nil) {
        if let browser { compactBrowser = browser }
        tab = .timeline
        if let panels = savedPanels.custom {
            let next = browser.map { panels.revealingCompactViewer(browser: $0) } ?? panels.revealingCompactTimeline
            if next != panels { arrangement = next }
        }
    }

    private var arrangement: PanelArrangement {
        get { savedPanels.custom ?? startingPanels(separate: landscapeSplit) }
        nonmutating set { dockData = (try? JSONEncoder().encode(newValue)) ?? Data() }
    }

    private var currentWorkspace: WorkspaceConfiguration {
        WorkspaceConfiguration(panels: savedPanels.custom, tab: tab, separate: landscapeSplit,
                               timelineFirst: timelineFirst, browserRight: browserRight,
                               monitorPercent: monitorPercent, browserPercent: browserPercent)
    }

    private func applyWorkspace(_ layout: WorkspaceConfiguration) {
        guard layout.isValid else { return }
        if currentWorkspace != layout { previousWorkspace = currentWorkspace }
        // Keep the compact phone and portrait split independent of iPad presets.
        requestedLandscapeSplit = layout.separate
        browserRight = layout.browserRight
        timelineFirst = layout.timelineFirst
        storedMonitorPercent = layout.monitorPercent
        storedBrowserPercent = layout.browserPercent
        appliedTab = layout.tab.rawValue
        sessionTab = layout.tab
        if let panels = layout.panels { arrangement = panels }
        else { dockData = Data() }
        showWorkspaces = false
    }

    private func startingPanels(separate: Bool) -> PanelArrangement {
        currentWorkspace.arrangement(separate: separate)
    }

    private func startDocking(floating: Bool) {
        var panels = startingPanels(separate: true)
        if floating { panels.float(.controls) }
        arrangement = panels
    }

    // Mirror explicit choices only. A saved workspace can show several tabs at
    // once, so inferring focus on rotation would override the compact default.
    private func selectPane(_ pane: EditorPane) {
        switch pane {
        case .effects: tab = .effects
        case .controls: tab = .controls
        case .project:
            compactBrowser = true
            tab = .project
        case .program:
            compactBrowser = false
            tab = .timeline
        case .sequence: tab = .timeline
        case .source, .colour, .mixer, .captions, .transcript: break
        }
        // An already active dock tab only changes focus. Avoid writing
        // the same layout or elevating a window unless it is behind another.
        if var panels = savedPanels.custom,
           !panels.isVisible(pane) || (panels.windows.contains(pane) && panels.windows.last != pane) {
            panels.reveal(pane)
            arrangement = panels
        }
    }

    private var sourceAction: OpenInSource? {
        guard arrangement.dock(of: .source) != nil || arrangement.windows.contains(.source) else { return nil }
        return OpenInSource { id in
            guard let panels = savedPanels.custom,
                  panels.dock(of: .source) != nil || panels.windows.contains(.source),
                  sourceSession.open(id, model: model) else { return }
            arrangement.reveal(.source)
        }
    }

    private func workspace(_ canvas: PanelLayout) -> some View {
        let binding = Binding(get: { arrangement }, set: { arrangement = $0 })
        return PanelWorkspace(arrangement: binding, layout: canvas, monitorPercent: monitorSize,
                              browserPercent: browserSize, resizingEnabled: !model.isDragging && !showVoiceOver,
                              restore: restoreLayout, select: selectPane) { pane in
            switch pane {
            case .project:
                mediaList.environment(\.openInSource, sourceAction)
            case .program:
                VStack(spacing: 0) {
                    PanelToolbar(pane: .program, originalHeader: arrangement.usesOriginalHeader(.program)) { available in
                        programTools(available: available)
                            .frame(width: available, alignment: .trailing)
                    }
                    .background { WorkspaceStrip() }
                    preview
                    EditorTransport(model: model, player: model.player).frame(height: 48)
                }
            case .sequence:
                sequence(docked: true, compact: false)
            case .source: WorkspaceSource(model: model, session: sourceSession)
            case .colour: WorkspaceColour(model: model)
            case .mixer: WorkspaceMixer(model: model)
            case .captions: WorkspaceCaptions(model: model)
            case .transcript: WorkspaceTranscript(model: model)
            case .effects, .controls:
                let separate = arrangement.floating || arrangement.dock(of: .controls) != arrangement.dock(of: .effects)
                EditorEffects(model: model, controls: pane == .controls, paired: separate) {
                    // A visible inspector already follows this clip. A hidden
                    // one (e.g. behind Source) must open after an explicit Add.
                    if !arrangement.isVisible(.controls) || arrangement.floating { selectPane(.controls) }
                }
                .environment(\.effectDragSession, arrangement.isVisible(.sequence) || (separate && arrangement.isVisible(.controls))
                             ? timelineZoom.mediaSession : nil)
            }
        }
        .environment(\.workspaceColourVisible, arrangement.isVisible(.colour))
        .environment(\.workspaceMixerPresented, $showMixer)
    }

    private func setSplit(_ enabled: Bool) {
        splitEffects = enabled
        // Leave unreadable data alone until the user explicitly chooses a layout.
        if savedPanels.corrupt { dockData = Data() }
        requestedLandscapeSplit = enabled
    }

    private func restorePanels() {
        dockData = Data()
        appliedTab = nil
        sessionTab = .project
    }

    private func restoreLayout() {
        restorePanels()
        setSplit(false)
        timelineFirst = false
        browserRight = false
        storedMonitorPercent = 50
        storedBrowserPercent = 42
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

    private func projectBar(_ viewport: WorkspaceViewport, width: CGFloat) -> some View {
        let docked = viewport == .desktop
        let showLabels = docked && !typeSize.isAccessibilitySize
        return HStack(spacing: 6) {
            Button {
                homeRequest.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "house.fill").font(.system(size: 17, weight: .medium))
                    if showLabels { Text("Home").font(.footnote.weight(.semibold)) }
                }
                    .padding(.horizontal, showLabels ? 10 : 0)
                    .frame(minWidth: 44, minHeight: 44)
                    .background(Studio.sky.opacity(0.12), in: Rectangle().inset(by: 4))
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Back to projects")
            .accessibilityHint(model.isImporting ? "Return when importing finishes." : "Save and return to Home.")
            Divider().frame(height: 18)
            Text(model.project.name)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.leading, 5)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            // Side-by-side phones omit the Program header. Keep its quality control
            // directly reachable during playback instead of burying it in Layout.
            if viewport == .phoneColumns {
                if showBrowser {
                    PreviewQualityMenu(model: model, showStats: $showPlaybackStats, guides: $programGuides,
                                       resolution: nil, inspection: programInspection)
                        .labelStyle(.iconOnly)
                } else {
                    programTools(available: max(44, width - 345))
                }
                Divider().frame(height: 18)
            }
            // One permanent anchor, even when the originating palette, dock
            // or software keyboard is no longer on screen.
            AutoCaptionButton(model: model, showsLabel: showLabels, editorWidth: width, presented: $showCaptions)
                .font(.system(size: 17))
                .disabled(showVoiceOver || showWorkspaces)
            Divider().frame(height: 18)
            layoutMenu(viewport)
                .disabled(showVoiceOver || showWorkspaces)
        }
        .tint(Studio.sky)
        .frame(height: 44)
        .background(Studio.canvas)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func programTools(available: CGFloat) -> some View {
        let nested = available < 112
        let compact = available < 280 || typeSize.isAccessibilitySize
        return HStack(spacing: 4) {
            if !nested {
                ProgramZoomMenu(view: programInspection)
                    .disabled(!model.isOpen || model.project.isEmpty || model.isDragging)
            }
            if available >= 160 {
                ProgramComparisonMenu(model: model, inspection: programInspection)
                    .disabled(!model.isOpen || model.project.isEmpty || model.isDragging)
            }
            PreviewQualityMenu(model: model, showStats: $showPlaybackStats, guides: $programGuides,
                               resolution: compact ? nil : resolution, inspection: programInspection,
                               zoomInMenu: nested, compareInMenu: available < 160)
                .labelStyle(.iconOnly)
                .font(.system(size: 16))
        }
        .lineLimit(1)
    }

    private func panelHeader(_ title: String, note: String, panel: Panel) -> some View {
        let pane: EditorPane = panel == .monitor ? .program : .sequence
        return HStack(spacing: 4) {
            WorkspaceTab(title: title, selected: true, adaptivePane: pane)
                .modifier(PanelTabDrag(pane: pane, fallback: panel.rawValue))
                .accessibilityLabel("Move \(title)")
                .accessibilityHint("Drag onto another panel or use the Layout menu.")
                .accessibilityAddTraits(.isHeader)
            if panel == .monitor {
                GeometryReader { area in
                    programTools(available: area.size.width)
                        .frame(width: area.size.width, alignment: .trailing)
                }
                .frame(minWidth: 44, maxHeight: 44)
            } else {
                Spacer(minLength: 4)
                Text(note).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .padding(.trailing, 10)
    }

    private func effectsPanel(controls: Bool, paired: Bool = false) -> some View {
        EditorEffects(model: model, controls: controls, paired: paired) {
            if !paired { selectPane(.controls) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WorkspaceStrip.surface)
    }

    private func inspector(width: CGFloat) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                WorkspaceTab(title: "Effect Controls", selected: true, adaptivePane: .controls)
                    .modifier(PanelTabDrag(pane: .controls))
                    .accessibilityHint("Drag to move this panel.")
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button {
                    setSplit(false)
                } label: {
                    WorkspaceIcon(symbol: "xmark")
                }
                .accessibilityLabel("Combine effects tabs")
            }
            .background { WorkspaceStrip() }
            effectsPanel(controls: true, paired: true)
        }
        .background(WorkspaceStrip.surface)
        .frame(width: width)
    }

    private var mobileEffects: some View {
        GeometryReader { area in
            let split = InspectorSizing.Split(size: area.size, headingHeight: effectHeading,
                                              editing: effectInputPanel != nil)
            let layout = switch split.layout {
            case .rows: AnyLayout(VStackLayout(spacing: 0))
            case .columns: AnyLayout(HStackLayout(spacing: 0))
            case .activeOnly: AnyLayout(ZStackLayout())
            }
            // Keep both scroll positions and the TextField itself alive when
            // the keyboard changes the layout. Never change the saved split.
            layout {
                ForEach([false, true], id: \.self) { controls in
                    let pane: Tab = controls ? .controls : .effects
                    let hidden = split.layout == .activeOnly && (effectInputPanel ?? tab) != pane
                    if controls && split.layout != .activeOnly { Divider() }
                    VStack(spacing: 0) {
                        if split.headings {
                            Text(pane.rawValue)
                                .font(.caption.bold()).foregroundStyle(Studio.sky)
                                .lineLimit(1).minimumScaleFactor(0.7)
                                .frame(height: effectHeading)
                                .accessibilityAddTraits(.isHeader)
                        }
                        effectsPanel(controls: controls, paired: true)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(hidden ? 0 : 1)
                    .allowsHitTesting(!hidden)
                    .accessibilityHidden(hidden)
                    .onPreferenceChange(ProjectInputActive.self) { active in
                        if active { effectInputPanel = pane }
                        else if effectInputPanel == pane { effectInputPanel = nil }
                    }
                }
            }
        }
        .onDisappear { effectInputPanel = nil }
    }

    private func tabs(first: Tab, separate: Bool = false) -> some View {
        let items: [Tab] = separate ? [first, .effects] : [first, .effects, .controls]
        let movable = first == .project
        return HStack(spacing: 0) {
            ForEach(items, id: \.self) { item in
                let active = item.isSelected(for: tab, separateInspector: separate)
                Button {
                    switch item {
                    case .effects, .controls: selectPane(item.pane)
                    case .project: tab = item
                    case .timeline: showTimeline()
                    }
                } label: {
                    WorkspaceTab(title: item.rawValue, selected: active, adaptivePane: item.pane)
                }
                .buttonStyle(.plain)
                .help(item.rawValue)
                .accessibilityLabel(item.rawValue)
                .accessibilityHint(movable ? "Drag to a divider to insert, a tab bar to group or a panel to swap." : "")
                .accessibilityAddTraits(active ? .isSelected : [])
                .modifier(PanelTabDrag(pane: movable ? item.pane : nil))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 44)
        .background { WorkspaceStrip() }
    }

    private func sequence(docked: Bool, compact: Bool, joined: Bool = false) -> some View {
        GeometryReader { area in
            // Effects already scrolls. Giving it a second, fixed-height scroll
            // view hides the last controls behind the keyboard in Split View.
            let inspector = !docked && (tab == .effects || tab == .controls)
            let mode = SequenceViewport(height: area.size.height, joined: joined, inspector: inspector)
            let minimum = PanelLayout.contentHeight(.sequence)
            let body = sequenceBody(docked: docked, compact: compact, joined: joined)
            if mode == .scrollAll {
                ScrollView {
                    VStack(spacing: 0) {
                        if !joined { sequenceHeader(docked: docked) }
                        body
                    }
                    .frame(height: minimum)
                }
            } else {
                VStack(spacing: 0) {
                    if !joined { sequenceHeader(docked: docked) }
                    if mode == .scrollBody {
                        ScrollView {
                            body.frame(height: minimum - SequenceViewport.header)
                        }
                    } else {
                        body
                    }
                }
            }
        }
        .environment(\.extendingClipSelection, extendingSelection)
    }

    private func sequenceBody(docked: Bool, compact: Bool, joined: Bool) -> some View {
        VStack(spacing: 0) {
            if !docked && (tab == .effects || tab == .controls) {
                if splitEffects {
                    mobileEffects
                } else {
                    effectsPanel(controls: tab == .controls)
                }
            } else {
                HStack(spacing: 0) {
                    if joined {
                        WorkspaceTab(title: "Sequence", selected: true)
                            .modifier(PanelTabDrag(pane: .sequence, fallback: Panel.sequence.rawValue))
                            .accessibilityLabel("Move Sequence")
                            .accessibilityHint("Drag onto another panel or use the Layout menu.")
                            .accessibilityAddTraits(.isHeader)
                        VStack(spacing: 2) {
                            Text("Main").font(.caption.weight(.medium))
                            Text(timecode(model.project.duration)).font(.caption2.monospacedDigit())
                                .foregroundStyle(Studio.muted)
                        }
                        .frame(width: 88, height: 44)
                        .overlay(alignment: .bottom) { Rectangle().fill(Studio.sky).frame(height: 2) }
                    }
                    multiSelectButton
                    EditorTools(model: model, showsTitles: !compact && !typeSize.isAccessibilitySize,
                                desktopZoom: joined ? timelineZoom : nil, openVoiceOver: { showVoiceOver = true },
                                splitHint: $splitHint)
                }
                .frame(height: compact || joined ? 44 : 56)
                // A gesture reapplies its original tracks, overwriting any second-finger edit.
                .disabled(model.isDragging)
                .background(WorkspaceStrip.surface)
                EditorTimeline(model: model, duckingTrack: $duckingTrack) { cut = TransitionCut(id: $0) }
            }
        }
    }

    private func sequenceHeader(docked: Bool) -> some View {
        Group {
            if docked && savedPanels.custom != nil {
                PanelToolbar(pane: .sequence, originalHeader: arrangement.usesOriginalHeader(.sequence)) { width in
                    HStack(spacing: 0) {
                        let room = max(44, width - 44)
                        ViewThatFits(in: .horizontal) {
                            if !typeSize.isAccessibilitySize {
                                HStack(spacing: 4) {
                                    sequenceDuration
                                    TimelineZoomButtons(zoom: timelineZoom)
                                }
                            }
                            HStack(spacing: 4) {
                                sequenceDuration
                                compactZoom
                            }
                            compactZoom
                        }
                        .frame(width: room, alignment: .trailing)
                        linkAction(reserve: width >= 88)
                    }
                }
            } else {
                standardSequenceHeader(docked: docked)
            }
        }
        .disabled(model.isDragging)
        .background { WorkspaceStrip() }
    }

    private var sequenceDuration: some View {
        Text(timecode(model.project.duration))
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .fixedSize()
            .accessibilityLabel("Sequence duration")
            .accessibilityValue(timecode(model.project.duration))
    }

    private var compactZoom: some View {
        Menu {
            Section("Duration " + timecode(model.project.duration)) { zoomActions }
        } label: {
            Image(systemName: "plus.magnifyingglass")
                .font(.system(size: 16))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Timeline zoom")
    }

    private func standardSequenceHeader(docked: Bool) -> some View {
        HStack(spacing: 0) {
            if docked {
                panelHeader("Sequence", note: timecode(model.project.duration), panel: .sequence)
                ViewThatFits(in: .horizontal) {
                    TimelineZoomButtons(zoom: timelineZoom)
                    zoomMenu
                }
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
                    showTimeline(browser: !showBrowser)
                } label: {
                    WorkspaceIcon(symbol: showBrowser ? "play.rectangle" : "photo.on.rectangle")
                }
                .accessibilityLabel(showBrowser ? "Show preview" : "Show media browser")
            }
            linkAction(reserve: !docked)
        }
    }

    @ViewBuilder private func linkAction(reserve: Bool) -> some View {
        if let clip = model.selectedClip, let location = model.project.locate(clip.id),
           !model.project.tracks[location.track].locked {
            ClipLinkAction(model: model, clip: clip, compact: true)
        } else if reserve {
            // Keep neighbouring buttons still when a clip is selected.
            Color.clear.frame(width: 44, height: 44).allowsHitTesting(false)
        }
    }

    @State private var selectionModeProject: UUID?
    private var extendingSelection: Bool { selectionModeProject == model.project.id }

    private var multiSelectButton: some View {
        Button {
            selectionModeProject = extendingSelection ? nil : model.project.id
        } label: {
            Image(systemName: extendingSelection ? "checkmark.circle.fill" : "checkmark.circle")
                .foregroundStyle(extendingSelection ? Color.accentColor : Color.primary)
                .frame(width: 44, height: 44)
                .background(Color.accentColor.opacity(extendingSelection ? 0.16 : 0), in: .rect(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!model.isOpen || model.project.isEmpty)
        .accessibilityLabel("Select multiple clips")
        .accessibilityValue(extendingSelection ? "On" : "Off")
        .accessibilityHint("Tap clips to toggle them. Hold an empty area, then drag to select a range.")
        .accessibilityIdentifier("timeline.multiselect")
    }

    @ViewBuilder private var zoomActions: some View {
        Button("Zoom in timeline", systemImage: "plus") { timelineZoom.surface?.changeZoom(.wider) }
        Button("Zoom out timeline", systemImage: "minus") { timelineZoom.surface?.changeZoom(.narrower) }
        Button("Fit sequence", systemImage: "arrow.left.and.right") { timelineZoom.surface?.changeZoom(.fit) }
    }

    private var zoomMenu: some View {
        Menu {
            zoomActions
        } label: {
            Label("Timeline zoom", systemImage: "plus.magnifyingglass").frame(minHeight: 44)
        }
    }

    private var cannotLeaveProject: Bool {
        model.isImporting || !model.isOpen || model.exporter.isExporting || model.isRecordingVoiceOver
            || model.pendingVoiceOvers > 0
    }

    private func layoutMenu(_ viewport: WorkspaceViewport) -> some View {
        let docked = viewport == .desktop
        return Menu {
            Button("Restore layout", systemImage: "arrow.counterclockwise", action: restoreLayout)
            if docked {
                Button("Workspaces", systemImage: "rectangle.3.group") { showWorkspaces = true }
                    .disabled(showVoiceOver || model.isDragging)
                Menu("Show panel", systemImage: "rectangle.split.3x1") {
                    ForEach(EditorPane.tools, id: \.self) { tool in
                        Button(tool.rawValue) { arrangement.showTool(tool) }
                    }
                }
                .disabled(showVoiceOver || model.isDragging)
                if savedPanels.custom == nil {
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
                if savedPanels.custom != nil && arrangement.floating {
                    Button("Dock Effect Controls") { arrangement.dock(.controls) }
                } else {
                    Button("Float Effect Controls", systemImage: "rectangle.on.rectangle") { startDocking(floating: true) }
                }
            }
            Divider()
            Button("Projects", systemImage: "folder") { homeRequest.toggle() }
            Button("Versions", systemImage: "clock.arrow.circlepath") {
                model.player.pause()
                showVersions = true
            }
            .disabled(cannotLeaveProject)
            Button("Project settings", systemImage: "slider.horizontal.3") {
                model.player.pause()
                showProjectSettings = true
            }
            .disabled(cannotLeaveProject)
            Divider()
            Button("Audio mixer", systemImage: "slider.vertical.3") { showMixer = true }
                .disabled(cannotLeaveProject || model.isDragging)
            Button("Render cache", systemImage: "film.stack") {
                model.player.pause()
                showRenderSettings = true
            }
            .disabled(cannotLeaveProject)
            Toggle("Show both effects panels", isOn: Binding(
                get: { docked ? landscapeSplit : splitEffects },
                set: { enabled in
                    setSplit(enabled)
                    if enabled { tab = .effects }
                }
            ))
            .disabled(docked && savedPanels.custom != nil)
            Toggle(viewport.orderTitle, isOn: $timelineFirst)
            if UIDevice.current.userInterfaceIdiom == .pad && supportsMultipleWindows {
                Button("Open Effect Controls Window", systemImage: "macwindow.badge.plus") {
                    controlWindows.connect(controlWindowID, model: model, mask: $activeMask, origin: controlAnchor.scene)
                    openWindow(value: controlWindowID)
                }
                .disabled(cannotLeaveProject)
            }
            PictureFitMenu(title: "Fit for new clips", fit: model.project.settings.defaultFit,
                           select: model.setDefaultFit)
            if viewport == .rows && showBrowser {
                PreviewQualityMenu(model: model, showStats: $showPlaybackStats, guides: $programGuides,
                                   resolution: nil, inspection: programInspection)
            }
            Picker("Preview size", selection: monitorSize) {
                if ![40, 50, 60].contains(monitorPercent) {
                    Text("\(monitorPercent)%").tag(monitorPercent)
                }
                ForEach([40, 50, 60], id: \.self) { Text("\($0)%").tag($0) }
            }
            Button("Transcript", systemImage: "text.quote") {
                model.player.pause()
                showTranscript = true
            }
            .disabled(cannotLeaveProject)
            if docked {
                // Only an explicit switch should move Project. Restoring a saved
                // workspace already supplies every panel position.
                Toggle("Browser on right", isOn: Binding(get: { browserRight }, set: { right in
                    browserRight = right
                    if savedPanels.custom != nil { arrangement.move(.project, to: right ? .right : .left, swap: true) }
                }))
                let separate = landscapeSplit || savedPanels.custom != nil
                Picker(separate ? "Side panel size" : "Browser width", selection: browserSize) {
                    if ![36, 42, 48].contains(browserPercent) {
                        Text(separate ? "Custom" : "\(browserPercent)%").tag(browserPercent)
                    }
                    ForEach([36, 42, 48], id: \.self) { value in
                        let label = value == 36 ? "Small" : (value == 42 ? "Medium" : "Large")
                        Text(separate ? label : "\(value)%").tag(value)
                    }
                }
            }
            if !docked && (tab == .timeline || tab == .project) { zoomMenu }
            Divider()
            Button("Command palette", systemImage: "command") {
                activeMask = nil
                commandSheet = .palette(inputID: nil)
            }
                .disabled(cannotLeaveProject)
            Button("Keyboard shortcuts", systemImage: "keyboard") { commandSheet = .shortcuts }
                .disabled(cannotLeaveProject)
        } label: {
            WorkspaceIcon(symbol: "rectangle.3.group", pointSize: 17)
        }
        .menuOrder(.fixed)
        .accessibilityLabel("Layout")
        .sheet(isPresented: $showMixer) {
            TrackMixerPanel(model: model)
                .presentationDetents([.height(492), .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showVersions) {
            ProjectVersions(model: model, keeper: model.versionKeeper)
        }
    }

    // The engine keeps one player for the life of the model. Selection, undo and alerts
    // can refresh overlays without asking the engine for a new preview surface.
    private struct ProgramSurface: View, Equatable {
        private let model: EditorModel
        private let identity: ObjectIdentifier

        init(model: EditorModel) {
            self.model = model
            identity = ObjectIdentifier(model)
        }

        nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.identity == rhs.identity
        }

        var body: some View { model.editorPreview }
    }

    @ViewBuilder private var splitNotice: some View {
        if splitHint != nil { SplitHintBanner(model: model, hint: $splitHint) }
    }

    private var preview: some View {
        ZStack {
            // Keep the area outside the exported frame distinct from black in the picture.
            Color(red: 0.034, green: 0.041, blue: 0.055)
            if !model.isOpen {
                ProgressView("Opening project…")
            } else if model.project.isEmpty {
                Button { selectPane(.project) } label: {
                    Label("Add media to begin", systemImage: "plus.rectangle.on.rectangle")
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 44)
                }
                .accessibilityHint("Show the media browser.")
                .disabled(model.isImporting || model.isDragging)
            } else {
                let settings = model.project.settings
                ProgramMonitor(model: model, view: programInspection, pixels: CGSize(width: settings.width, height: settings.height),
                               guides: programGuides) {
                    ProgramSurface(model: model).equatable()
                } handles: {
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
        GeometryReader { area in
            let layout = MediaPanelLayout(size: area.size)
            ScrollView(layout.contentHeight > area.size.height ? .vertical : [], showsIndicators: false) {
                browserContent(layout)
                    .frame(width: area.size.width, height: layout.contentHeight)
            }
        }
        .modifier(MediaDropTarget(model: model))
    }

    private func mediaTab(photos: Bool) -> some View {
        let selected = browsePhotos == photos
        return ViewThatFits {
            Text(photos ? "Gallery" : "Project media").fixedSize()
            Image(systemName: photos ? "photo.on.rectangle" : "film.stack")
                .font(.system(size: 16))
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(selected ? Color.white : Studio.muted)
        .padding(.horizontal, 7)
        .frame(minWidth: 44, minHeight: 44)
        .background(selected ? Studio.card : .clear)
        .overlay(alignment: .bottom) {
            if selected { Rectangle().fill(Studio.sky).frame(height: 2) }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
    }

    private func browserContent(_ layout: MediaPanelLayout) -> some View {
        // Keep the same Photos selection, open bin and keyboard focus when resizing.
        let inset = layout.projectInset
        let rail = layout.rail && inset == 0
        return VStack(spacing: 0) {
            if browsePhotos {
                PhotoBrowser(model: model, minimum: layout.galleryMinimum, leadingInset: inset) {
                    findingMedia = true
                    browsePhotos = false
                }
            } else {
                ProjectBinBrowser(model: model, leadingInset: inset, finding: $findingMedia) {
                    projectGrid(compact: layout.compactTiles)
                }
            }
        }
        .padding(.leading, rail ? 53 : 0)
        .padding(.top, rail || inset > 0 ? 0 : 45)
        .overlay(alignment: .topLeading) {
            if rail {
                ScrollView(.vertical) {
                    VStack(spacing: 0) {
                        mediaSources(rail: true)
                        MediaPasteButton(model: model, identifier: "browser.paste", compact: true)
                    }
                }
                .frame(width: 52)
                .overlay(alignment: .trailing) { Rectangle().fill(Studio.line).frame(width: 1).allowsHitTesting(false) }
            } else {
                HStack(spacing: 0) {
                    mediaSources(rail: false)
                    Spacer(minLength: 0)
                    MediaPasteButton(model: model, identifier: "browser.paste", compact: inset > 0 || layout.size.width < 208)
                        .frame(width: inset > 0 ? 48 : nil)
                    if inset > 0 { Divider().frame(height: 22) }
                }
                .frame(width: inset > 0 ? inset : nil, height: 45)
                .overlay(alignment: .bottom) { Divider() }
            }
        }
        .background(WorkspaceStrip.surface)
    }

    private func mediaSources(rail: Bool) -> some View {
        ForEach([true, false], id: \.self) { photos in
            Button {
                if browsePhotos != photos { findingMedia = false }
                browsePhotos = photos
            } label: {
                if rail {
                    Image(systemName: photos ? "photo.on.rectangle" : "film.stack")
                        .font(.system(size: 16))
                        .foregroundStyle(browsePhotos == photos ? Studio.sky : Studio.muted)
                        .frame(width: 52, height: 44)
                        .contentShape(Rectangle())
                        .overlay(alignment: .leading) {
                            if browsePhotos == photos { Rectangle().fill(Studio.sky).frame(width: 2) }
                        }
                } else {
                    mediaTab(photos: photos)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(photos ? "Gallery" : "Project media")
            .accessibilityAddTraits(browsePhotos == photos ? .isSelected : [])
            .help(photos ? "Gallery" : "Project media")
        }
    }

    private func projectGrid(compact: Bool) -> some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: compact ? 128 : 112), spacing: compact ? 6 : 10)],
                      spacing: compact ? 3 : 12) {
                ForEach(model.project.media) { item in
                    HStack(spacing: 0) {
                        projectItem(item, compact: compact)
                        SourceOpenButton(id: item.id, media: item, name: item.name)
                    }
                }
            }
            .padding(.horizontal, compact ? 5 : 10)
            .padding(.vertical, compact ? 0 : 10)
        }
    }

    private func projectItem(_ item: MediaItem, compact: Bool) -> some View {
        Button {
            if item.isEmptySequence {
                model.player.pause()
                model.openSequence(item.id)
            } else {
                model.place(item.id)
            }
        } label: {
            MediaTile(model: model, item: item, compact: compact)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.isEmptySequence ? "Open \(item.name)" : "Add \(item.name) at playhead")
        .disabled(item.isEmptySequence && !model.canManageSequences)
        .accessibilityValue(item.animation?.isAnimated == true ? "Animated image" :
            (item.duration > .zero ? model.project.settings.frameRate.timecode(item.duration) : ""))
        .disabled(!model.isOpen || model.isDragging)
        .modifier(ProjectItemDrag(model: model, itemID: item.id, source: item))
    }
}
