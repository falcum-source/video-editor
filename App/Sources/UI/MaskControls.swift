import EditorCore
import SwiftUI

private struct EditingMaskKey: EnvironmentKey {
    static let defaultValue: Binding<UUID?> = .constant(nil)
}

extension EnvironmentValues {
    var editingMask: Binding<UUID?> {
        get { self[EditingMaskKey.self] }
        set { self[EditingMaskKey.self] = newValue }
    }
}

struct MaskControls: View {
    @ObservedObject var model: EditorModel
    let clip: Clip
    @Environment(\.editingMask) private var editing

    var body: some View {
        VStack(spacing: 4) {
            Menu {
                Picker("Blend mode", selection: Binding(
                    get: { clip.blendMode },
                    set: { mode in
                        model.edit("Blend mode") { try $0.setBlendMode(mode, of: clip.id) }
                    }
                )) {
                    ForEach(EditorCore.BlendMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                LabeledContent("Blend mode", value: clip.blendMode.title)
                    .frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Blend mode")
            .accessibilityValue(clip.blendMode.title)
            if let kind = model.project.mediaItem(clip.mediaID)?.kind, kind == .video || kind == .image {
                RotoscopeInspector(model: model, clip: clip)
                    .id(clip.id)
            }
            Menu {
                ForEach(MaskShape.allCases, id: \.self) { shape in
                    Button(shape.title, systemImage: shape == .ellipse ? "circle" : "rectangle") {
                        var id: UUID?
                        if model.edit("Add mask", { id = try $0.addMask(shape, to: clip.id).id }) {
                            open(id)
                        }
                    }
                }
            } label: {
                Label("Add mask", systemImage: "plus.circle").frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(StudioButton())
            ForEach(clip.masks) { mask in
                card(mask)
            }
            Divider()
        }
        .onDisappear { editing.wrappedValue = nil }
        .onChange(of: clip.masks.map(\.id)) { _, ids in
            if let id = editing.wrappedValue, !ids.contains(id) { editing.wrappedValue = nil }
        }
    }

    private func open(_ id: UUID?) {
        model.player.pause()
        if !(clip.start..<clip.end).contains(model.player.time) { model.editorSeek(clip.start) }
        editing.wrappedValue = id
    }

    private func card(_ mask: EditorCore.Mask) -> some View {
        let expanded = editing.wrappedValue == mask.id
        let index = clip.masks.firstIndex { $0.id == mask.id } ?? 0
        let name = "\(mask.shape.title) \(index + 1)"
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button {
                    if expanded { editing.wrappedValue = nil } else { open(mask.id) }
                } label: {
                    Label(name, systemImage: expanded ? "chevron.down" : "chevron.right")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("\(name) mask")
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                Button(role: .destructive) {
                    model.edit("Remove mask") { try $0.removeMask(mask.id, from: clip.id) }
                } label: {
                    Image(systemName: "trash").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Remove \(name) mask")
            }
            if expanded {
                Toggle("Invert mask", isOn: Binding(
                    get: { mask.inverted },
                    set: { inverted in
                        model.edit("Invert mask") { project in
                            try project.updateMask(mask.id, in: clip.id) { $0.inverted = inverted }
                        }
                    }
                ))
                .frame(minHeight: 44)
                Text("Drag on the preview to move. Pinch or twist with two fingers to resize or rotate.")
                    .font(.caption).foregroundStyle(.secondary)
                if !clip.freeze, let item = model.project.mediaItem(clip.mediaID), item.kind == .video {
                    MaskTrackingControl(model: model, clip: clip, mask: mask, progress: model.analysis)
                        .disabled(item.fileName.isEmpty || !model.isOpen)
                }
                ForEach(MaskParameter.allCases, id: \.self) { parameter in
                    if parameter != .roundness || mask.shape == .rectangle {
                        MaskSlider(model: model, player: model.player, clip: clip, mask: mask, parameter: parameter)
                    }
                }
            }
        }
        .padding(6)
        .background(Studio.card, in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct MaskTrackingControl: View {
    let model: EditorModel
    let clip: Clip
    let mask: EditorCore.Mask
    @ObservedObject var progress: AnalysisProgress
    @State private var showing = false
    @State private var followSize = true
    @State private var running = false

    private var replacesKeys: Bool {
        mask.centerX.isAnimated || mask.centerY.isAnimated ||
            (followSize && (mask.width.isAnimated || mask.height.isAnimated))
    }

    var body: some View {
        Button {
            model.player.pause()
            guard (clip.start..<clip.end).contains(model.player.time) else {
                model.message = "Move the playhead inside this clip before tracking."
                return
            }
            showing = true
        } label: {
            Label("Track mask", systemImage: "viewfinder")
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(Color.accentColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 5))
        }
        .disabled(progress.isRunning || model.isDragging)
        .sheet(isPresented: $showing) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if running {
                            ProgressView("Tracking mask", value: progress.fraction)
                            Button("Cancel tracking") { model.cancelAnalysis() }
                                .frame(minHeight: 44)
                                .disabled(progress.kind != .track || progress.clipID != clip.id)
                        } else {
                            Text("Follow the subject in both directions from the playhead. Check playback afterwards. Tracking can stop early if the subject leaves view.")
                            Toggle("Follow size", isOn: $followSize).frame(minHeight: 44)
                            if replacesKeys {
                                Text(followSize ? "Tracking replaces position and size keyframes in the tracked range."
                                                : "Tracking replaces position keyframes in the tracked range.")
                                    .foregroundStyle(.orange)
                            }
                            Button(action: start) {
                                Text("Start tracking").fontWeight(.semibold)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 5))
                            }
                            .disabled(progress.isRunning)
                        }
                    }
                    .font(.subheadline)
                    .padding()
                }
                .navigationTitle("Track mask")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if !running {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { showing = false }.frame(minHeight: 44)
                        }
                    }
                }
            }
            .preferredColorScheme(.dark)
            .presentationDetents([.medium, .large])
            .interactiveDismissDisabled(running)
        }
    }

    private func start() {
        guard !running, !progress.isRunning, !model.isDragging, model.selection == clip.id else { return }
        let time = model.player.time
        running = true
        Task { @MainActor in
            await model.trackMask(clipID: clip.id, maskID: mask.id, from: time, followSize: followSize)
            showing = false
            running = false
        }
    }
}

private struct MaskSlider: View {
    let model: EditorModel
    let player: PlayerEngine
    let clip: Clip
    let mask: EditorCore.Mask
    let parameter: MaskParameter
    @State private var editing = false

    var body: some View {
        AnimatedReadout(clock: player.clock, rate: model.project.settings.frameRate, clip: clip,
                        animated: mask[parameter].isAnimated) { time in
            controls(at: time)
        }
    }

    @ViewBuilder
    private func controls(at time: Time) -> some View {
        let track = KeyframeTrack.mask(mask, parameter)
        let value = track.value(in: clip, at: time)
        let outside = mask[parameter].isAnimated && !(clip.start...clip.end).contains(time)
        let label = value.formatted(.number.precision(.fractionLength(0...2))) + parameter.unit
        let name = "Mask \(parameter.title)"
        let binding = Binding<Double>(get: { value }, set: { updated in
            guard model.selection == clip.id, !model.isDragging || editing else { return }
            model.edit(name) {
                try $0.setMaskParameter(parameter, of: mask.id, in: clip.id, to: updated, at: time)
            }
        })
        VStack(spacing: 0) {
            HStack {
                Text(parameter.title)
                Spacer(minLength: 0)
                Text(label).foregroundStyle(Color.accentColor)
                Button { binding.wrappedValue = parameter.defaultValue } label: {
                    Image(systemName: "arrow.counterclockwise").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Reset \(name)")
                .disabled(outside || value == parameter.defaultValue)
            }
            Slider(value: binding, in: parameter.range, onEditingChanged: edit)
                .frame(minHeight: 44)
                .disabled(outside)
                .accessibilityLabel(name)
                .accessibilityValue(label)
            if parameter == .rotation {
                // A slider spans a hundred turns each way. Allow single-degree changes too.
                Stepper("Mask rotation", value: binding, in: parameter.range, step: 1, onEditingChanged: edit)
                    .labelsHidden()
                    .frame(minHeight: 44)
                    .disabled(outside)
                    .accessibilityValue(label)
            }
            KeyframeControls(model: model, player: player, clip: clip, track: track, name: name)
        }
        .onDisappear { edit(false) }
    }

    private func edit(_ active: Bool) {
        guard active != editing, !active || !model.isDragging else { return }
        editing = active
        if active {
            player.pause()
            model.beginDrag()
        } else {
            model.endDrag("Adjust mask")
        }
    }
}
