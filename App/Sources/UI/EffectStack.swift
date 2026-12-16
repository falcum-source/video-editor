import EditorCore
import SwiftUI

struct EffectBrowser: View {
    let model: EditorModel
    @Binding var state: EffectBrowserState
    let width: CGFloat
    let target: EffectTarget?
    let revealControls: () -> Void

    init(model: EditorModel, state: Binding<EffectBrowserState>, width: CGFloat, clip: Clip?, group: EffectSelection? = nil, revealControls: @escaping () -> Void) {
        self.model = model
        _state = state
        self.width = width
        target = clip.map { EffectTarget(model: model, clip: $0, group: group) }
        self.revealControls = revealControls
    }

    private struct Sample {
        let kind: EffectKind
        let target: EffectTarget?
    }

    @State private var preview: Sample?
    @Environment(\.effectDragSession) private var session
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .caption2) private var captionWidth = EffectPreviewGrid.minimum

    var body: some View {
        EffectBrowserToolbar(state: $state, selected: target != nil, width: width)
        let kinds = state.category.matching(state.search)
        if kinds.isEmpty {
            Text("No matching effects").foregroundStyle(Studio.muted)
        } else {
            previews(kinds)
                .onChange(of: target) { _, _ in preview = nil }
        }
        if state.search == nil {
            if target == nil {
                Text("Tap to preview. Select a video clip to add effects.")
                    .font(.caption).foregroundStyle(Studio.muted)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) { menus }
                VStack(spacing: 5) { menus }
            }
            .buttonStyle(.plain)
            .disabled(target == nil || model.isDragging)
        }
        Divider()
    }

    private func previews(_ kinds: [EffectKind]) -> some View {
        // Size the very first frame from the host. Starting at two columns and
        // reacting after layout made tiles jump as soon as Effects opened.
        let grid = EffectPreviewGrid(width: width, scaledMinimum: captionWidth, accessibility: typeSize.isAccessibilitySize)
        let column = GridItem(.flexible(minimum: 44), spacing: EffectPreviewGrid.gap, alignment: .top)
        return LazyVGrid(columns: Array(repeating: column, count: grid.columns), spacing: 6) {
            ForEach(kinds, id: \.self) { kind in
                tile(kind, grid: grid)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity)
    }

    @ViewBuilder private var menus: some View {
        Menu {
            ForEach(EffectKind.gaming, id: \.self) { kind in
                Button(kind.title) { add(kind) }
            }
        } label: {
            category("Gaming", icon: "gamecontroller")
        }
        .accessibilityLabel("Gaming")
        Menu {
            ForEach(EffectPreset.builtIn) { preset in
                Button(preset.name) {
                    if target?.apply(preset, to: model) == true { revealControls() }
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
        .background(Studio.card)
        .overlay { Rectangle().strokeBorder(Studio.line) }
        .contentShape(Rectangle())
    }

    private func add(_ kind: EffectKind) {
        if target?.apply(kind, to: model) == true { revealControls() }
    }

    @ViewBuilder
    private func tile(_ kind: EffectKind, grid: EffectPreviewGrid) -> some View {
        let title = EffectPreviewGrid.title(kind)
        let latest = target?.clip.effects.last?.kind
        let browsing = target == nil || state.previewFirst
        let button = Button {
            if browsing {
                guard model.selection == target?.selectionID else { return }
                preview = Sample(kind: kind, target: target)
            } else {
                add(kind)
            }
        } label: {
            VStack(spacing: 3) {
                Image(kind.previewAsset)
                    .renderingMode(.original)
                    .resizable()
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .overlay {
                        Rectangle().strokeBorder(latest == kind ? Studio.sky : Studio.line,
                                                 lineWidth: latest == kind ? 2 : 1)
                    }
                    .accessibilityHidden(true)
                Text(grid.caption(kind))
                    .font(.caption2.weight(.medium))
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(0.9)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(session == nil ? (browsing ? "Preview \(title)" : "Add \(title) · Hold for a larger preview")
              : "Drag \(title) onto a visible video clip or into Effect Controls.")
        .accessibilityLabel(browsing ? "Preview \(title)" : "Add \(title)")
        .accessibilityHint(browsing ? "Shows a larger sample." : addHint)
        .accessibilityIdentifier((browsing ? "effect.preview." : "effect.add.") + kind.rawValue)
        .disabled(model.isDragging)
        .popover(isPresented: Binding(
            get: { preview?.kind == kind },
            set: { if !$0 && preview?.kind == kind { preview = nil } }
        )) {
            if let sample = preview, sample.kind == kind { sampleView(sample, title: title) }
        }

        if let session {
            button.onDrag {
                EffectDragSnapshot.provider(kind, source: target, model: model, session: session)
            } preview: {
                Image(kind.previewAsset).resizable().frame(width: 144, height: 81)
            }
        } else if browsing {
            button
        } else {
            button.contextMenu {
                Button("Add \(title)", systemImage: "plus") { add(kind) }
                    .disabled(model.isDragging)
            } preview: {
                Image(kind.previewAsset).resizable().frame(width: 240, height: 135)
            }
        }
    }

    private var addHint: String {
        if let group = target?.group { return "Adds this effect to all \(group.clips.count) selected video clips." }
        return "Adds this effect and opens Effect Controls."
    }

    private func sampleView(_ sample: Sample, title: String) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button { preview = nil } label: {
                    Text(sample.target == nil ? "Done" : "Cancel")
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityIdentifier("effect.preview.done")
                Spacer(minLength: 0)
                if let original = sample.target {
                    Button {
                        guard preview?.kind == sample.kind else { return }
                        preview = nil
                        if original.apply(sample.kind, to: model) { revealControls() }
                    } label: {
                        Text("Add").fontWeight(.semibold).frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .disabled(!original.ready(model))
                    .accessibilityLabel("Add \(title)")
                    .accessibilityIdentifier("effect.preview.apply")
                }
            }
            ScrollView {
                VStack(spacing: 8) {
                    Image(sample.kind.previewAsset).resizable().aspectRatio(16.0 / 9, contentMode: .fit)
                        .accessibilityHidden(true)
                    Text(title).font(.headline)
                    if let count = sample.target?.group?.clips.count {
                        Text("Add to \(count) video clips").font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Text(sample.target == nil ? "Select a video clip to add this effect." : "Sample image")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .multilineTextAlignment(.center)
                .padding(.bottom, 8)
            }
        }
        .padding(.horizontal, 10)
        .frame(width: 260, height: 270)
        .presentationCompactAdaptation(.popover)
    }
}

extension EffectKind {
    // Pre-rendered samples use the system image cache. Browsing never requests a video frame.
    var previewAsset: String { "EffectPreview_\(rawValue)" }
}

struct EffectStack: View {
    @ObservedObject var model: EditorModel
    let clip: Clip
    let reader: ScrollViewProxy
    let viewport: CGFloat
    private struct Start: Hashable { let id: UUID }
    @State private var destination: UUID?
    @State private var expanded: UUID?

    var body: some View {
        VStack(spacing: 4) {
            ForEach(Array(clip.effects.enumerated()), id: \.element.id) { index, effect in
                card(effect, index: index)
            }
        }
        .onChange(of: expanded) { _, id in
            // With no anchor SwiftUI scrolls only the distance required, so
            // adding a second effect needn't push the first one out of reach.
            if let id { reader.scrollTo(Start(id: id)) }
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
                disclosure(effect, index: index, folded: folded)
                removeButton(effect)
            }
            VStack(spacing: 0) {
                disclosure(effect, index: index, folded: folded)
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
            guard !model.isDragging, model.selection == clip.id, model.selectedPictures == nil else { return }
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

    private func disclosure(_ effect: Effect, index: Int, folded: Bool) -> some View {
        Button {
            expanded = folded ? effect.id : nil
        } label: {
            HStack(spacing: 4) {
                Image(systemName: folded ? "chevron.right" : "chevron.down").font(.caption2)
                Text("\(index + 1). \(effect.kind.title)")
                    .font(.caption.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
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
            guard !model.isDragging, model.selection == clip.id, model.selectedPictures == nil else { return }
            model.edit("Remove effect") { try $0.removeEffect(effect.id, from: clip.id) }
        } label: {
            Image(systemName: "xmark").frame(width: 44, height: 44)
        }
        .accessibilityLabel("Remove \(effect.kind.title)")
        .accessibilityIdentifier("effect.remove.\(effect.kind.rawValue)")
    }

    private func card(_ effect: Effect, index: Int) -> some View {
        let folded = expanded != effect.id
        return VStack(spacing: 0) {
            heading(effect, index: index, folded: folded)
                .disabled(model.isDragging)
                .buttonStyle(.plain)
                .background { WorkspaceStrip() }
            if !folded {
                ForEach(effect.kind.parameters, id: \.key) { parameter in
                    Divider()
                    EffectParameterSlider(model: model, player: model.player, clip: clip, effect: effect, parameter: parameter)
                }
            }
        }
        .background(WorkspaceStrip.surface)
        .background(alignment: .top) {
            // Bound the target to the header and first parameter. A whole
            // expanded card can be much taller than a landscape inspector.
            if !folded {
                Color.clear.frame(height: min(180, max(0, viewport - 2)))
                    .id(Start(id: effect.id))
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            Rectangle()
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
        guard !model.isDragging, model.selection == clip.id, model.selectedPictures == nil,
              clip.effects.indices.contains(index), clip.effects[index].id != id,
              clip.effects.contains(where: { $0.id == id }) else { return false }
        // Only the drop changes the project, so even a long drag creates one undo step.
        return model.edit("Move effect") { try $0.moveEffect(id, in: clip.id, to: index) }
    }
}

struct EffectParameterSlider: View {
    @ObservedObject var model: EditorModel
    let player: PlayerEngine
    let clip: Clip
    let effect: Effect
    let parameter: EffectParameter
    var shared: SharedEffect? = nil

    var body: some View {
        let anchor = shared?.animatedClip(parameter.key)
        AnimatedReadout(clock: player.clock, rate: model.project.settings.frameRate, clip: anchor ?? clip,
                        animated: animated || anchor != nil) { playhead in
            controls(at: playhead)
        }
    }

    @ViewBuilder
    private func controls(at playhead: Time) -> some View {
        let mixed = shared?.mixed(parameter.key, at: playhead) == true
        let outside = shared.map { !$0.editable(parameter.key, at: playhead) }
            ?? (animated && !(clip.start...clip.end).contains(playhead))
        let source = clip.sourceTime(at: playhead)
        let isQuality = effect.kind == .motionBlur && parameter.key == "quality"
        let choices = effect.kind.options(parameter.key)
        let current = effect.value(parameter.key, at: source)
        let value = isQuality ? current.rounded() : current
        let label = effect.kind == .crop
            ? value.formatted(.percent.precision(.fractionLength(0...1)))
            : value.formatted(.number.precision(.fractionLength(0...2))) + parameter.unit
        let binding = Binding<Double>(get: { value }, set: setValue)
        let reading = mixed ? "—" : label
        InspectorParameterRow(title: parameter.title, reading: choices == nil ? reading : nil,
                              detail: detail(outside: outside, mixed: mixed, quality: isQuality, value: value)) {
            Button {
                guard !model.isDragging else { return }
                player.pause()
                setValue(parameter.defaultValue)
            } label: {
                Image(systemName: "arrow.counterclockwise").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Reset \(parameter.title)")
            .disabled(outside || model.isDragging || (!mixed && value == parameter.defaultValue))
        } input: {
            if let choices {
                let index = Int(value.rounded())
                let choice = mixed ? "—" : (choices.indices.contains(index) ? choices[index] : parameter.title)
                Menu {
                    if mixed {
                        ForEach(choices.indices, id: \.self) { option in
                            Button(choices[option]) {
                                guard !model.isDragging else { return }
                                player.pause()
                                setValue(Double(option))
                            }
                        }
                    } else {
                        Picker(parameter.title, selection: Binding(
                            get: { index },
                            set: {
                                guard !model.isDragging, shared != nil || model.selection == clip.id else { return }
                                player.pause()
                                setValue(Double($0))
                            }
                        )) {
                            ForEach(choices.indices, id: \.self) { option in
                                Text(choices[option]).tag(option)
                            }
                        }
                        .pickerStyle(.inline)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(choice).fixedSize(horizontal: false, vertical: true)
                        Image(systemName: "chevron.down").font(.system(size: 11))
                    }
                    .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Studio.sky)
                .accessibilityLabel(parameter.title)
                .accessibilityValue(mixed ? "Mixed" : choice)
                .accessibilityIdentifier("effect.parameter.\(effect.kind.rawValue).\(parameter.key)")
                .disabled(outside || model.isDragging)
            } else {
                InspectorSlider(model: model, label: parameter.title, reading: mixed ? "Mixed" : label, value: binding,
                                limits: parameter.range, step: isQuality ? 1 : nil,
                                action: shared == nil ? "Adjust effect" : "Adjust effects",
                                identifier: "effect.parameter.\(effect.kind.rawValue).\(parameter.key)")
                    .disabled(outside)
                    .padding(.horizontal, 6)
            }
        } keys: {
            if shared == nil {
                EffectKeyframes(model: model, clip: clip, effect: effect, parameter: parameter)
            }
        }
        .font(.caption.monospacedDigit())
    }

    private var animated: Bool { effect.parameters[parameter.key]?.keyframes.isEmpty == false }

    private func detail(outside: Bool, mixed: Bool, quality: Bool, value: Double) -> String? {
        if shared?.animatedClip(parameter.key) != nil {
            return outside ? "Move inside all keyed clips or select one clip." : "Updates animated clips at the playhead."
        }
        return quality && !mixed ? qualityHint(value) : nil
    }

    private func qualityHint(_ value: Double) -> String {
        switch value {
        case 1: return "Clip transforms only"
        case 2: return "Optical flow at quarter resolution"
        default: return "Optical flow at half resolution"
        }
    }

    private func setValue(_ value: Double) {
        if let shared {
            model.editShared(shared, .value(parameter.key, value, player.time), action: "Adjust effects")
            return
        }
        guard model.selection == clip.id, model.selectedPictures == nil else { return }
        model.edit("Adjust effect") { project in
            try project.setEffectParameter(parameter.key, of: effect.id, in: clip.id, to: value,
                                           at: animated ? player.time : nil)
        }
    }
}
