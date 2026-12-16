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
                if kind == .video, !clip.freeze {
                    MaskAnalysisButton(model: model, clip: clip, mask: nil, progress: model.analysis)
                        .id("faces-\(clip.id)")
                }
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
            if clip.masks.contains(where: { $0.mode != .cut }) {
                Text("Review every frame before sharing. Tracked masks can miss faces or move off target.")
                    .font(.caption).foregroundStyle(Studio.gold)
            }
            if clip.movesTrackedRedaction, model.project.mediaItem(clip.mediaID)?.kind == .video {
                Text("Tracked areas are obscured before and after moving effects. Check both positions.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !clip.freeze, clip.slowMotionQuality != .frameSampling, clip.speedBounds.lowerBound < 1,
               clip.masks.contains(where: \.hasTrackedRedaction) {
                Text("Slow motion uses frame sampling while tracked blur or pixelation is active.")
                    .font(.caption).foregroundStyle(.secondary)
            }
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
                    Label(mask.mode == .cut ? name : name + " · " + mask.mode.title, systemImage: expanded ? "chevron.down" : "chevron.right")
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
                MaskTreatment(model: model, clipID: clip.id, mask: mask)
                if mask.mode != .cut && mask.inverted {
                    Text("Inverted. The inside of this mask stays visible.")
                        .font(.caption).foregroundStyle(Studio.gold)
                }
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
                    MaskAnalysisButton(model: model, clip: clip, mask: mask, progress: model.analysis)
                        .disabled(item.fileName.isEmpty || !model.isOpen)
                }
                ForEach(MaskParameter.allCases, id: \.self) { parameter in
                    if parameter != .roundness || mask.shape == .rectangle {
                        MaskSlider(model: model, player: model.player, clip: clip, mask: mask, parameter: parameter)
                    }
                }
            }
        }
        .padding(5)
        .background(WorkspaceStrip.surface)
        .overlay { Rectangle().strokeBorder(WorkspaceStrip.edge).allowsHitTesting(false) }
    }
}

private struct MaskSlider: View {
    let model: EditorModel
    let player: PlayerEngine
    let clip: Clip
    let mask: EditorCore.Mask
    let parameter: MaskParameter
    @State private var stepping: KeyframeDragSession?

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
            guard model.selection == clip.id else { return }
            model.edit(name) {
                try $0.setMaskParameter(parameter, of: mask.id, in: clip.id, to: updated, at: time)
            }
        })
        VStack(spacing: 0) {
            InspectorParameterHeading(title: parameter.title, reading: label) {
                Button {
                    guard !model.isDragging else { return }
                    binding.wrappedValue = parameter.defaultValue
                } label: {
                    Image(systemName: "arrow.counterclockwise").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Reset \(name)")
                .disabled(outside || value == parameter.defaultValue)
            }
            InspectorSlider(model: model, label: name, reading: label, value: binding,
                            limits: parameter.range, action: "Adjust mask")
                .disabled(outside)
            if parameter == .rotation {
                // A slider spans a hundred turns each way. Allow single-degree changes too.
                let angle = Binding<Double>(get: { value }, set: { amount in
                    if let stepping {
                        guard stepping.accepts(model, clip: clip.id, property: track.graphProperty) else { return }
                    } else if model.isDragging { return }
                    binding.wrappedValue = amount
                })
                Stepper("Mask rotation", value: angle, in: parameter.range, step: 1, onEditingChanged: step)
                    .labelsHidden()
                    .frame(minHeight: 44)
                    .disabled(outside || (model.isDragging && stepping == nil))
                    .accessibilityValue(label)
            }
            KeyframeControls(model: model, player: player, clip: clip, track: track, name: name)
        }
        .onDisappear { step(false) }
    }

    private func step(_ active: Bool) {
        let property = KeyframedProperty.mask(mask.id, parameter)
        if active {
            guard stepping == nil, model.selection == clip.id else { return }
            stepping = KeyframeDragSession(model, clip: clip.id, property: property)
        } else if let stepping {
            self.stepping = nil
            _ = stepping.finish(model, clip: clip.id, property: property, action: "Adjust mask")
        }
    }
}
