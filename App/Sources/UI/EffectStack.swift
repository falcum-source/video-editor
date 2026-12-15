import EditorCore
import SwiftUI

struct EffectBrowser: View {
    @ObservedObject var model: EditorModel
    let clip: Clip
    let revealControls: () -> Void

    var body: some View {
        let kinds = EffectKind.allCases.sorted { $0 == .motionBlur && $1 != .motionBlur }
        Text("Video effects").font(.headline)
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 118), spacing: 6)], spacing: 6) {
            ForEach(kinds, id: \.self) { kind in
                Button {
                    model.player.pause()
                    let added = model.edit("Add effect") { _ = try $0.addEffect(kind, to: clip.id) }
                    if added { revealControls() }
                } label: {
                    Label(kind.title, systemImage: "plus.circle")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Add \(kind.title)")
                .accessibilityIdentifier("effect.add.\(kind.rawValue)")
            }
        }
        Divider()
    }
}

struct EffectStack: View {
    @ObservedObject var model: EditorModel
    let clip: Clip
    @State private var destination: UUID?

    var body: some View {
        if !clip.effects.isEmpty {
            Text("Applied effects").font(.headline)
            ForEach(clip.effects) { effect in
                card(effect)
            }
            Divider()
        }
    }

    private func card(_ effect: Effect) -> some View {
        let index = clip.effects.firstIndex { $0.id == effect.id } ?? 0
        return VStack(spacing: 4) {
            Text("\(index + 1). \(effect.kind.title)")
                .fontWeight(.semibold)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 0) {
                if clip.effects.count > 1 {
                    Menu {
                        Button("Move up", systemImage: "arrow.up") { move(effect.id, to: index - 1) }
                            .disabled(index == 0)
                        Button("Move down", systemImage: "arrow.down") { move(effect.id, to: index + 1) }
                            .disabled(index + 1 == clip.effects.count)
                    } label: {
                        Image(systemName: "line.3.horizontal").frame(width: 44, height: 44)
                    }
                    .draggable(effect.id.uuidString)
                    .accessibilityLabel("Move \(effect.kind.title)")
                    .accessibilityHint("Drag onto another effect or choose a direction.")
                }
                Spacer(minLength: 0)
                Toggle(effect.kind.title, isOn: Binding(
                    get: { effect.enabled },
                    set: { enabled in
                        model.edit("Toggle effect") { try $0.setEffectEnabled(effect.id, in: clip.id, enabled) }
                    }
                ))
                .labelsHidden()
                .frame(minHeight: 44)
                .accessibilityLabel("\(effect.kind.title), effect \(index + 1)")
                Button(role: .destructive) {
                    model.edit("Remove effect") { try $0.removeEffect(effect.id, from: clip.id) }
                } label: {
                    Image(systemName: "trash").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Remove \(effect.kind.title)")
                .accessibilityIdentifier("effect.remove.\(effect.kind.rawValue)")
            }
            ForEach(effect.kind.parameters, id: \.key) { parameter in
                EffectParameterSlider(model: model, player: model.player, clip: clip, effect: effect, parameter: parameter)
            }
        }
        .padding(6)
        .background(Color(uiColor: .tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            if destination == effect.id {
                RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 2)
            }
        }
        .dropDestination(for: String.self) { items, _ in
            guard items.count == 1, let id = UUID(uuidString: items[0]) else { return false }
            return move(id, to: index)
        } isTargeted: { hovering in
            if hovering { destination = effect.id }
            else if destination == effect.id { destination = nil }
        }
    }

    @discardableResult
    private func move(_ id: UUID, to index: Int) -> Bool {
        guard clip.effects.indices.contains(index), clip.effects[index].id != id,
              clip.effects.contains(where: { $0.id == id }) else { return false }
        // Only the drop changes the project, so even a long drag creates one undo step.
        return model.edit("Move effect") { try $0.moveEffect(id, in: clip.id, to: index) }
    }
}

private struct EffectParameterSlider: View {
    @ObservedObject var model: EditorModel
    let player: PlayerEngine
    let clip: Clip
    let effect: Effect
    let parameter: EffectParameter
    @State private var editing = false

    var body: some View {
        AnimatedReadout(clock: player.clock, rate: model.project.settings.frameRate, clip: clip,
                        animated: animated) { playhead in
            controls(at: playhead)
        }
    }

    @ViewBuilder
    private func controls(at playhead: Time) -> some View {
        let outside = animated && !(clip.start...clip.end).contains(playhead)
        let source = clip.sourceTime(at: playhead)
        let isQuality = effect.kind == .motionBlur && parameter.key == "quality"
        let current = effect.value(parameter.key, at: source)
        let value = isQuality ? current.rounded() : current
        let label = value.formatted(.number.precision(.fractionLength(0...2))) + parameter.unit
        let binding = Binding<Double>(get: { value }, set: setValue)
        VStack(spacing: 0) {
            HStack {
                Text(parameter.title)
                Spacer(minLength: 0)
                Text(label).foregroundStyle(Color.accentColor)
                Button { setValue(parameter.defaultValue) } label: {
                    Image(systemName: "arrow.counterclockwise").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Reset \(parameter.title)")
                .disabled(outside || value == parameter.defaultValue)
            }
            if isQuality {
                Text(qualityHint(value)).font(.caption).foregroundStyle(.secondary)
            }
            slider(binding, stepped: isQuality)
                .frame(minHeight: 44)
                .disabled(outside)
                .accessibilityLabel(parameter.title)
                .accessibilityValue(label)
                .accessibilityIdentifier("effect.parameter.\(effect.kind.rawValue).\(parameter.key)")
            EffectKeyframes(model: model, clip: clip, effect: effect, parameter: parameter)
        }
        .onDisappear { edit(false) }
    }

    private var animated: Bool { effect.parameters[parameter.key]?.keyframes.isEmpty == false }

    @ViewBuilder
    private func slider(_ binding: Binding<Double>, stepped: Bool) -> some View {
        if stepped {
            Slider(value: binding, in: parameter.range, step: 1, onEditingChanged: edit)
        } else {
            Slider(value: binding, in: parameter.range, onEditingChanged: edit)
        }
    }

    private func qualityHint(_ value: Double) -> String {
        switch value {
        case 1: return "Clip transforms only"
        case 2: return "Optical flow at quarter resolution"
        default: return "Optical flow at half resolution"
        }
    }

    private func setValue(_ value: Double) {
        guard model.selection == clip.id else { return }
        model.edit("Adjust effect") { project in
            try project.setEffectParameter(parameter.key, of: effect.id, in: clip.id, to: value,
                                           at: animated ? player.time : nil)
        }
    }

    private func edit(_ active: Bool) {
        guard active != editing else { return }
        editing = active
        if active {
            player.pause()
            model.beginDrag()
        } else {
            model.endDrag("Adjust effect")
        }
    }
}
