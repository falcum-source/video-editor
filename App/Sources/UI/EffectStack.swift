import EditorCore
import SwiftUI

struct EffectBrowser: View {
    @ObservedObject var model: EditorModel
    let clip: Clip?
    let revealControls: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .caption2) private var captionWidth: CGFloat = 66

    var body: some View {
        StudioHeading("Video effects")
        // Size the grid from its own panel. A landscape phone can have much less
        // room here than the horizontal size class suggests.
        ViewThatFits(in: .horizontal) {
            if !typeSize.isAccessibilitySize { previews(columns: 3) }
            previews(columns: 2)
            previews(columns: 1)
        }
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 5) { menus }
            VStack(spacing: 5) { menus }
        }
        .buttonStyle(.plain)
        .disabled(clip == nil)
        Divider()
    }

    private func previews(columns: Int) -> some View {
        let width = columns == 1 ? 44 : CGFloat(columns) * max(captionWidth, 66) + CGFloat(columns - 1) * 5
        let column = GridItem(.flexible(minimum: 44), spacing: 5, alignment: .top)
        return LazyVGrid(columns: Array(repeating: column, count: columns), spacing: 6) {
            tile(.motionBlur)
            // Show Crop directly while keeping its entry in the Gaming menu.
            tile(.crop)
            ForEach(EffectKind.allCases.filter {
                $0 != .motionBlur && $0 != .crop && !EffectKind.gaming.contains($0)
            }, id: \.self) { kind in
                tile(kind)
            }
        }
        .frame(minWidth: width, idealWidth: width, maxWidth: .infinity)
    }

    @ViewBuilder private var menus: some View {
        Menu {
            ForEach(EffectKind.gaming, id: \.self) { kind in
                Button { add(kind) } label: {
                    Label {
                        Text(kind.title)
                    } icon: {
                        Image(kind.previewAsset).renderingMode(.original)
                    }
                }
                .accessibilityLabel(kind.title)
            }
        } label: {
            category("Gaming", icon: "gamecontroller")
        }
        .accessibilityLabel("Gaming")
        Menu {
            ForEach(EffectPreset.builtIn) { preset in
                Button(preset.name) {
                    guard let clip, model.selection == clip.id else { return }
                    model.player.pause()
                    if model.applyEffectPreset(preset, to: clip.id) { revealControls() }
                }
            }
        } label: {
            category("Presets", icon: "wand.and.stars")
        }
        .accessibilityLabel("Presets")
    }

    private func category(_ title: String, icon: String) -> some View {
        HStack(spacing: 4) {
            if !typeSize.isAccessibilitySize { Image(systemName: icon).foregroundStyle(Studio.sky) }
            Text(title).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Image(systemName: "chevron.down").font(.system(size: 11)).foregroundStyle(Studio.muted)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 6)
        .frame(minWidth: 44, minHeight: 44)
        .background(Studio.card, in: .rect(cornerRadius: 5))
        .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(Studio.line) }
        .contentShape(Rectangle())
    }

    private func add(_ kind: EffectKind) {
        guard let clip, model.selection == clip.id else { return }
        model.player.pause()
        let added = model.edit("Add effect") { _ = try $0.addEffect(kind, to: clip.id) }
        if added { revealControls() }
    }

    private func tile(_ kind: EffectKind) -> some View {
        let title = kind == .gaussianBlur ? "Gaussian blur" : kind.title
        let latest = clip?.effects.last?.kind == kind
        return Button {
            add(kind)
        } label: {
            VStack(spacing: 3) {
                Image(kind.previewAsset)
                    .renderingMode(.original)
                    .resizable()
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .overlay {
                        if latest { Rectangle().strokeBorder(Studio.sky, lineWidth: 2) }
                    }
                    .accessibilityHidden(true)
                Text(title)
                    .font(.caption2.weight(.medium))
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(0.9)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(clip == nil)
        .accessibilityLabel("Add \(title)")
        .accessibilityIdentifier("effect.add.\(kind.rawValue)")
    }
}

extension EffectKind {
    // Pre-rendered samples use the system image cache. Browsing never requests a video frame.
    var previewAsset: String { "EffectPreview_\(rawValue)" }
}

struct EffectStack: View {
    @ObservedObject var model: EditorModel
    let clip: Clip
    @State private var destination: UUID?
    @State private var expanded: UUID?

    var body: some View {
        ForEach(clip.effects) { effect in
            card(effect)
        }
        .onChange(of: clip.effects.map(\.id), initial: true) { previous, current in
            if previous == current {
                expanded = current.last
            } else if let added = current.last(where: { !previous.contains($0) }) {
                expanded = added
            } else if let expanded, !current.contains(expanded) {
                self.expanded = nil
            }
        }
    }

    // Three fixed buttons leave only 56 pt for the disclosure in a 208 pt inspector.
    // Let the name use the full card width when a single line would be squeezed.
    private func heading(_ effect: Effect, index: Int, folded: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                actions(effect, index: index)
                disclosure(effect, folded: folded)
                removeButton(effect)
            }
            VStack(spacing: 0) {
                disclosure(effect, folded: folded)
                    .padding(.horizontal, 8)
                HStack(spacing: 0) {
                    actions(effect, index: index)
                    Spacer(minLength: 0)
                    removeButton(effect)
                }
            }
        }
    }

    @ViewBuilder private func actions(_ effect: Effect, index: Int) -> some View {
        if clip.effects.count > 1 {
            Menu {
                Button("Move up", systemImage: "arrow.up") { move(effect.id, to: index - 1) }
                    .disabled(index == 0)
                Button("Move down", systemImage: "arrow.down") { move(effect.id, to: index + 1) }
                    .disabled(index + 1 == clip.effects.count)
            } label: {
                Image(systemName: "line.3.horizontal").font(.system(size: 16)).frame(width: 44, height: 44)
            }
            .draggable(effect.id.uuidString)
            .accessibilityLabel("Move \(effect.kind.title)")
            .accessibilityHint("Drag onto another effect or choose a direction.")
        }
        Button {
            model.edit("Toggle effect") { try $0.setEffectEnabled(effect.id, in: clip.id, !effect.enabled) }
        } label: {
            Text("ƒx").italic().font(.callout).minimumScaleFactor(0.7).lineLimit(1)
                .foregroundStyle(effect.enabled ? Studio.sky : Studio.muted)
                .overlay { if !effect.enabled { Image(systemName: "line.diagonal") } }
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel("\(effect.kind.title), effect \(index + 1)")
        .accessibilityValue(effect.enabled ? "Enabled" : "Bypassed")
    }

    private func disclosure(_ effect: Effect, folded: Bool) -> some View {
        Button {
            expanded = folded ? effect.id : nil
        } label: {
            HStack(spacing: 4) {
                Image(systemName: folded ? "chevron.right" : "chevron.down").font(.caption2)
                Text(effect.kind.title)
                    .font(.caption.bold())
                    .multilineTextAlignment(.leading)
            }
            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(effect.kind.title)
        .accessibilityValue(folded ? "Collapsed" : "Expanded")
    }

    private func removeButton(_ effect: Effect) -> some View {
        Button(role: .destructive) {
            model.edit("Remove effect") { try $0.removeEffect(effect.id, from: clip.id) }
        } label: {
            Image(systemName: "xmark").frame(width: 44, height: 44)
        }
        .accessibilityLabel("Remove \(effect.kind.title)")
        .accessibilityIdentifier("effect.remove.\(effect.kind.rawValue)")
    }

    private func card(_ effect: Effect) -> some View {
        let index = clip.effects.firstIndex { $0.id == effect.id } ?? 0
        let folded = expanded != effect.id
        return VStack(spacing: 0) {
            heading(effect, index: index, folded: folded)
                .buttonStyle(.plain)
                .background(Studio.header)
            if !folded {
                ForEach(effect.kind.parameters, id: \.key) { parameter in
                    Divider()
                    EffectParameterSlider(model: model, player: model.player, clip: clip, effect: effect, parameter: parameter)
                        .padding(.horizontal, 8)
                }
            }
        }
        .background(Studio.card)
        .clipShape(.rect(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(destination == effect.id ? Studio.sky : Studio.line)
                .allowsHitTesting(false)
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
        let choices = effect.kind.options(parameter.key)
        let current = effect.value(parameter.key, at: source)
        let value = isQuality ? current.rounded() : current
        let label = effect.kind == .crop
            ? value.formatted(.percent.precision(.fractionLength(0...1)))
            : value.formatted(.number.precision(.fractionLength(0...2))) + parameter.unit
        let binding = Binding<Double>(get: { value }, set: setValue)
        VStack(spacing: 0) {
            HStack {
                Text(parameter.title)
                Spacer(minLength: 0)
                if choices == nil { Text(label).foregroundStyle(Studio.sky) }
                Button { setValue(parameter.defaultValue) } label: {
                    Image(systemName: "arrow.counterclockwise").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Reset \(parameter.title)")
                .disabled(outside || value == parameter.defaultValue)
            }
            if isQuality {
                Text(qualityHint(value)).font(.caption).foregroundStyle(.secondary)
            }
            if let choices {
                Picker(parameter.title, selection: Binding(
                    get: { Int(value.rounded()) },
                    set: { player.pause(); setValue(Double($0)) }
                )) {
                    ForEach(choices.indices, id: \.self) { index in
                        Text(choices[index]).tag(index)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityLabel(parameter.title)
                .disabled(outside)
            } else {
                InspectorSlider(model: model, label: parameter.title, reading: label, value: binding,
                                limits: parameter.range, step: isQuality ? 1 : nil, action: "Adjust effect",
                                identifier: "effect.parameter.\(effect.kind.rawValue).\(parameter.key)")
                    .disabled(outside)
            }
            EffectKeyframes(model: model, clip: clip, effect: effect, parameter: parameter)
        }
        .font(.caption.monospacedDigit())
    }

    private var animated: Bool { effect.parameters[parameter.key]?.keyframes.isEmpty == false }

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
}
