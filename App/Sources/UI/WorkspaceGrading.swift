import EditorCore
import SwiftUI

private struct WorkspaceColourKey: EnvironmentKey {
    static let defaultValue = false
}

private struct WorkspaceMixerKey: EnvironmentKey {
    static let defaultValue: Binding<Bool>? = nil
}

extension EnvironmentValues {
    var workspaceColourVisible: Bool {
        get { self[WorkspaceColourKey.self] }
        set { self[WorkspaceColourKey.self] = newValue }
    }

    var workspaceMixerPresented: Binding<Bool>? {
        get { self[WorkspaceMixerKey.self] }
        set { self[WorkspaceMixerKey.self] = newValue }
    }
}

enum WorkspaceInspector {
    static func inline(width: CGFloat, accessibility: Bool) -> Bool {
        width >= 200 && !accessibility
    }

    enum Target: Equatable {
        case selectVideo, locked, clip(UUID)
    }

    static func target(in project: Project, selection: UUID?) -> Target {
        guard let selection, let at = project.locate(selection) else { return .selectVideo }
        let track = project.tracks[at.track]
        guard track.kind == .video else { return .selectVideo }
        return track.locked ? .locked : .clip(selection)
    }

    static func strip(_ selected: MixStrip, in project: Project) -> MixStrip {
        switch selected {
        case .track(let id): return project.track(id) == nil ? .master : selected
        case .submix(let id): return project.submix(id) == nil ? .master : selected
        case .master: return .master
        }
    }
}

struct WorkspaceColour: View {
    @ObservedObject var model: EditorModel
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.inspectorTool) private var tool
    @State private var basic = true
    @State private var presented = false

    var body: some View {
        GeometryReader { area in
            let inline = WorkspaceInspector.inline(width: area.size.width, accessibility: typeSize.isAccessibilitySize)
            ScrollViewReader { reader in
                if inline && !presented {
                    controls
                } else {
                    WorkspaceOpenButton(name: "Open colour controls", icon: "circle.hexagongrid") {
                        presented = true
                    }
                    .disabled(model.isDragging)
                }
                // A preset or the adjacent inspector can request basic colour.
                // Consume it once so another tap returns to the same controls.
                Color.clear.frame(width: 0, height: 0)
                    .onChange(of: tool?.wrappedValue, initial: true) { _, next in
                        guard next == .colour else { return }
                        basic = true
                        if inline { reader.scrollTo("colour.start", anchor: .top) }
                        else { presented = true }
                        tool?.wrappedValue = nil
                    }
            }
        }
        .sheet(isPresented: $presented) {
            NavigationStack {
                controls
                    .navigationTitle("Colour")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { presented = false }
                        }
                    }
            }
            .preferredColorScheme(.dark)
        }
    }

    private var controls: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 5) {
                switch WorkspaceInspector.target(in: model.project, selection: model.selection) {
                case .selectVideo:
                    Text("Select a clip on a video track to adjust colour.").foregroundStyle(Studio.muted)
                case .locked:
                    Text("Unlock the track to change this clip.").foregroundStyle(Studio.muted)
                case .clip(let id):
                    if let clip = model.selectedClip, clip.id == id,
                       let item = model.project.mediaItem(clip.mediaID) {
                        Text(clip.name ?? item.name).fontWeight(.semibold).lineLimit(1)
                        ClipColourControls(model: model, clip: clip, showColour: $basic)
                            .id(id)
                    } else {
                        Text("Media unavailable").foregroundStyle(Studio.muted)
                    }
                }
            }
            .font(.footnote.monospacedDigit())
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .id("colour.start")
        }
        .scrollDismissesKeyboard(.interactively)
        .accessibilityIdentifier("workspace.colourControls")
    }
}

struct WorkspaceMixer: View {
    @ObservedObject var model: EditorModel
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.workspaceMixerPresented) private var presented
    @State private var selected: MixStrip = .master

    var body: some View {
        GeometryReader { area in
            if presented?.wrappedValue != true {
                if WorkspaceInspector.inline(width: area.size.width, accessibility: typeSize.isAccessibilitySize) {
                    mixer
                } else {
                    WorkspaceOpenButton(name: "Open audio mixer", icon: "slider.vertical.3") { open() }
                        .disabled(model.isDragging)
                }
            }
        }
    }

    private func open() {
        guard !model.isDragging else { return }
        presented?.wrappedValue = true
    }

    private var mixer: some View {
        let project = model.project
        let active = WorkspaceInspector.strip(selected, in: project)
        return ScrollView {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Picker("Channel", selection: Binding(get: { active }, set: { selected = $0 })) {
                        Text("Master").tag(MixStrip.master)
                        ForEach(project.mix.submixes) { Text($0.name).tag(MixStrip.submix($0.id)) }
                        ForEach(project.audioTracks + project.videoTracks) { Text($0.name).tag(MixStrip.track($0.id)) }
                    }
                    .pickerStyle(.menu)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .accessibilityIdentifier("workspace.mixerChannel")
                    Button { open() } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Open audio mixer")
                    .accessibilityHint("All channels, effects, sends and submixes.")
                }
                .disabled(model.isDragging)
                .padding(.horizontal, 4)
                Divider()
                channel(active, in: project).id(active)
            }
            .font(.footnote)
            .tint(Studio.sky)
        }
        .accessibilityIdentifier("workspace.mixerControls")
    }

    @ViewBuilder
    private func channel(_ strip: MixStrip, in project: Project) -> some View {
        switch strip {
        case .master:
            MixerChannel(model: model, strip: strip, title: "Master", gain: project.masterVolume, embedded: true)
        case .submix(let id):
            if let bus = project.submix(id) {
                MixerChannel(model: model, strip: strip, title: bus.name, gain: bus.volume, pan: bus.pan,
                             muted: bus.muted, solo: bus.solo, output: bus.output, embedded: true)
            }
        case .track(let id):
            if let track = project.track(id) {
                MixerChannel(model: model, strip: strip, title: track.name, gain: track.volume, pan: track.pan,
                             muted: track.muted, solo: track.solo, output: project.trackMix(id).output, embedded: true)
            }
        }
    }
}

private struct WorkspaceOpenButton: View {
    let name: String
    let icon: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ViewThatFits(in: .horizontal) {
                Label(name, systemImage: icon).fixedSize()
                Label("Open", systemImage: icon).fixedSize()
                Image(systemName: icon)
            }
            .font(.footnote.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .foregroundStyle(Studio.sky)
        .accessibilityLabel(name)
    }
}
